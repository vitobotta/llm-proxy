# frozen_string_literal: true

require "date"
require "uri"
require_relative "key_rotator"

module ConfigValidator
  MAX_MAX_ATTEMPTS = 10
  MAX_MAX_ROUNDS = 10
  MAX_PROBE_INTERVAL = 100_000
  MAX_SAMPLE_WINDOW = 86_400      # 1 day
  MAX_BACKOFF_BASE = 60
  MAX_MAX_REQUEST_BODY = 100 * 1024 * 1024  # 100 MB
  # Headers the proxy sets itself; configuring them has no effect because
  # build_upstream_request strips them to keep auth strategy authoritative.
  PROTECTED_HEADER_NAMES = %w[authorization x-api-key api-key host].freeze

  def self.validate!(config, log)
    errors, warnings = run_checks(config)

    warnings.each { |w| log.warn("Config warning: #{w}") }

    unless errors.empty?
      errors.each { |e| log.error("Config error: #{e}") }
      abort("Invalid configuration, exiting")
    end

    warnings
  end

  def self.validate(config, log)
    errors, warnings = run_checks(config)
    warnings.each { |w| log.warn("Config warning: #{w}") }
    [errors, warnings]
  end

  # True when a token is blank, shorter than 16 characters, or looks like the
  # example/placeholder values people copy from docs. Used for the validator
  # warning and for the production boot gate.
  def self.placeholder_token?(value)
    return false unless value.is_a?(String)
    stripped = value.strip
    stripped.empty? || stripped.length < 16 || stripped.match?(/change[-_ ]?me|your[-_ ]?secret|placeholder/i)
  end

  # `private` on `def self.x` in a module is a no-op — see private_class_method below.

  def self.run_checks(config)
    errors = []
    warnings = []

    unless config.is_a?(Hash)
      return [["Config root must be a mapping of top-level settings (got #{config.class})"], warnings]
    end

    # Reject scalar/list sections before any `config.dig(...)` below can raise
    # TypeError (e.g. `auth: false` or `performance: false`).
    %w[auth retries timeouts performance limits metrics logging tracking server].each do |k|
      v = config[k]
      errors << "'#{k}' must be a mapping" unless v.nil? || v.is_a?(Hash)
    end
    if config["metrics"].is_a?(Hash)
      tps_log = config["metrics"]["tps_log"]
      errors << "'metrics.tps_log' must be a mapping" unless tps_log.nil? || tps_log.is_a?(Hash)
    end
    return [errors, warnings] unless errors.empty?

    providers = config["providers"]
    if providers.nil? || (providers.is_a?(Hash) && providers.empty?)
      errors << "Missing 'providers' in config"
      providers = {}
    elsif !providers.is_a?(Hash)
      errors << "'providers' must be a mapping of provider name to settings"
      providers = {}
    end

    models = config["models"]
    if models.nil? || (models.is_a?(Array) && models.empty?)
      errors << "Missing 'models' in config"
      models = []
    elsif !models.is_a?(Array)
      errors << "'models' must be a list of model definitions"
      models = []
    end

    provider_keys = providers.keys

    providers.each do |name, p|
      unless p.is_a?(Hash)
        errors << "Provider '#{name}' must be a mapping of settings"
        next
      end
      api_keys = p["api_keys"]
      if !api_keys.nil? && !api_keys.is_a?(Array)
        errors << "Provider '#{name}' api_keys must be a list of non-empty strings"
      elsif api_keys.is_a?(Array)
        # Require real non-empty strings before any normalisation, so a
        # boolean/mapping/number can never silently become a credential.
        if api_keys.any? { |k| !k.is_a?(String) || k.strip.empty? }
          errors << "Provider '#{name}' api_keys entries must be non-empty strings"
        elsif api_keys.any? && p["api_key"].is_a?(String) && !p["api_key"].strip.empty?
          warnings << "Provider '#{name}' sets both api_key and api_keys — api_keys takes precedence"
        end
      end
      if p.key?("api_key") && !p["api_key"].nil?
        # A numeric key (common for local OpenAI-compatible servers) worked
        # before validation existed because KeyRotator stringifies it. Accept
        # it with a warning instead of aborting boot. Booleans, dates and
        # containers stay rejected. Ignore api_key when api_keys is present:
        # api_keys takes precedence.
        keys_present = api_keys.is_a?(Array) && api_keys.any?
        unless keys_present
          api_key = p["api_key"]
          if api_key.is_a?(Numeric)
            warnings << "Provider '#{name}' api_key is a number — quote it in config.yaml so it is read as a string"
          elsif !api_key.is_a?(String)
            errors << "Provider '#{name}' api_key must be a string"
          end
        end
      end
      if KeyRotator.extract_keys(p).empty?
        errors << "Provider '#{name}' has no api_key (set api_key or a non-empty api_keys list)"
      end
      errors.concat(validate_headers(p["headers"], "Provider '#{name}'"))
      warnings.concat(warn_protected_headers(p["headers"], "Provider '#{name}'"))
      if p["base_url"].nil? || p["base_url"].to_s.strip.empty?
        errors << "Provider '#{name}' has no base_url"
      elsif p["base_url"].is_a?(String)
        begin
          uri = URI.parse(p["base_url"].strip)
          unless uri.scheme&.match?(/\Ahttps?\z/)
            errors << "Provider '#{name}' base_url must use http or https scheme"
          end
          host = uri.host.to_s
          if host.match?(/\A(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|169\.254\.)/i)
            warnings << "Provider '#{name}' base_url points to a private/loopback address (#{host}) — ensure this is intentional"
          end
        rescue URI::InvalidURIError
          errors << "Provider '#{name}' base_url is not a valid URI"
        end
      end
    end

    models.each do |m|
      unless m.is_a?(Hash)
        errors << "Model entry must be a mapping (got #{m.class})"
        next
      end
      unless m["name"]
        errors << "Model entry missing 'name'"
        next
      end
      if m.key?("context_length") && (!m["context_length"].is_a?(Integer) || m["context_length"] <= 0)
        errors << "Model '#{m["name"]}' has invalid context_length (must be positive integer)"
      end
      unless m["providers"].is_a?(Array) && m["providers"].any?
        errors << if m["providers"].nil? || (m["providers"].is_a?(Array) && m["providers"].empty?)
          "Model '#{m["name"]}' has no providers"
        else
          "Model '#{m["name"]}' providers must be a list"
        end
        next
      end
      m["providers"].each do |p|
        unless p.is_a?(Hash)
          errors << "Model '#{m["name"]}' has a provider entry that is not a mapping"
          next
        end
        unless p["provider"]
          errors << "Model '#{m["name"]}' has a provider entry missing 'provider' key"
          next
        end
        unless provider_keys.include?(p["provider"])
          errors << "Model '#{m["name"]}' references unknown provider '#{p["provider"]}' (define it under 'providers')"
        end
        errors.concat(validate_headers(p["headers"], "Model '#{m["name"]}' provider '#{p["provider"]}'"))
        warnings.concat(warn_protected_headers(p["headers"], "Model '#{m["name"]}' provider '#{p["provider"]}'"))
      end
      if m.key?("probing_enabled") && ![true, false].include?(m["probing_enabled"])
        errors << "Model '#{m["name"]}' has invalid probing_enabled (must be true or false)"
      end
      if m.key?("auto_switch") && ![true, false].include?(m["auto_switch"])
        errors << "Model '#{m["name"]}' has invalid auto_switch (must be true or false)"
      end
      if m.key?("probe_interval") && (!m["probe_interval"].is_a?(Integer) || m["probe_interval"] <= 0)
        errors << "Model '#{m["name"]}' has invalid probe_interval (must be positive integer)"
      end
      if m.key?("ttft_timeout") && !m["ttft_timeout"].nil? && m["ttft_timeout"] != false
        n = m["ttft_timeout"]
        unless n.is_a?(Numeric) && n >= 1 && n <= 86_400
          errors << "Model '#{m["name"]}' has invalid ttft_timeout (must be 1..86400 seconds, or false to disable)"
        end
      end
    end

    # Duplicate model names silently clobber each other in ConfigStore's
    # models map (`models[name] = ...`), leaving the earlier definition and
    # its provider list dead. Reject them explicitly.
    models.filter_map { |m| m["name"] if m.is_a?(Hash) }.tally.each do |name, count|
      errors << "Duplicate model name '#{name}' defined #{count} times" if count > 1
    end

    unless providers.any?
      warnings << "No providers defined"
    end

    auth = config["auth"] || {}
    if auth.is_a?(Hash)
      token = auth["token"]
      if token.nil? || (token.is_a?(String) && token.strip.empty?)
        warnings << "auth.token is not set — incoming requests are unauthenticated; set auth.token to protect the proxy"
      end
      %w[token metrics_token].each do |key|
        next unless auth.key?(key)
        value = auth[key]
        # YAML null (blank `token:`) means unset, not an invalid type:
        # metrics_token nil falls back to auth.token and token nil disables auth.
        next if value.nil?
        if !value.is_a?(String) || value.strip.empty?
          errors << "auth.#{key} must be a non-empty string"
        elsif placeholder_token?(value)
          warnings << "auth.#{key} looks like a placeholder or is shorter than 16 characters — use a long random value (e.g. `openssl rand -hex 32`)"
        end
      end
      if token.is_a?(String) && !token.strip.empty?
        warnings << "Incoming request auth is enabled — clients must send Authorization: Bearer <token>"
      end
    end

    if (n = config.dig("retries", "max_attempts"))
      if !n.is_a?(Integer) || n < 1
        errors << "retries.max_attempts must be a positive integer (got #{n.inspect})"
      elsif n > MAX_MAX_ATTEMPTS
        errors << "retries.max_attempts is #{n}, refusing (>#{MAX_MAX_ATTEMPTS}). Reduce to keep request latency bounded."
      elsif n > 5
        warnings << "max_attempts > 5 may cause long retry loops"
      end
    end

    if (n = config.dig("retries", "backoff_base"))
      if !n.is_a?(Numeric) || n <= 0 || n > MAX_BACKOFF_BASE
        errors << "retries.backoff_base must be between 0 and #{MAX_BACKOFF_BASE} seconds (got #{n.inspect})"
      end
    end

    if (n = config.dig("retries", "max_rounds"))
      if !n.is_a?(Integer) || n < 1
        errors << "retries.max_rounds must be a positive integer (got #{n.inspect})"
      elsif n > MAX_MAX_ROUNDS
        errors << "retries.max_rounds is #{n}, refusing (>#{MAX_MAX_ROUNDS}). Reduce to keep request latency bounded."
      elsif n > 5
        warnings << "max_rounds > 5 may cause long retry loops"
      end
    end

    if (n = config.dig("performance", "probe_interval"))
      if !n.is_a?(Integer) || n < 1 || n > MAX_PROBE_INTERVAL
        errors << "performance.probe_interval must be 1..#{MAX_PROBE_INTERVAL} (got #{n.inspect})"
      end
    end

    if (n = config.dig("performance", "probe_max_per_minute"))
      if !n.is_a?(Integer) || n < 0 || n > 10_000
        errors << "performance.probe_max_per_minute must be 0..10000 (got #{n.inspect})"
      end
    end

    if (n = config.dig("performance", "quota_pause_default_seconds"))
      if !n.is_a?(Numeric) || n <= 0
        errors << "performance.quota_pause_default_seconds must be a positive number (got #{n.inspect})"
      end
    end

    if (hosts = config.dig("server", "allowed_hosts"))
      if !hosts.is_a?(Array) || hosts.any? { |h| !h.is_a?(String) || h.strip.empty? }
        errors << "server.allowed_hosts must be a list of non-empty hostnames"
      end
    end

    if (n = config.dig("performance", "sample_window"))
      if !n.is_a?(Integer) || n < 1 || n > MAX_SAMPLE_WINDOW
        errors << "performance.sample_window must be 1..#{MAX_SAMPLE_WINDOW} seconds (got #{n.inspect})"
      end
    end

    if (n = config.dig("limits", "max_request_body"))
      if !n.is_a?(Integer) || n < 1024 || n > MAX_MAX_REQUEST_BODY
        errors << "limits.max_request_body must be 1024..#{MAX_MAX_REQUEST_BODY} bytes (got #{n.inspect})"
      end
    end

    %w[open read write].each do |kind|
      if (n = config.dig("timeouts", kind))
        if !n.is_a?(Numeric) || n < 1 || n > 86_400
          errors << "timeouts.#{kind} must be 1..86400 seconds (got #{n.inspect})"
        end
      end
    end

    if (n = config.dig("timeouts", "ttft"))
      if !n.is_a?(Numeric) || n < 1 || n > 86_400
        errors << "timeouts.ttft must be 1..86400 seconds (got #{n.inspect})"
      end
    end

    if (n = config.dig("metrics", "tps_log", "interval"))
      if !n.is_a?(Integer) || n < 0 || n > 3600
        errors << "metrics.tps_log.interval must be 0..3600 seconds (got #{n.inspect})"
      end
    end
    if (n = config.dig("metrics", "tps_log", "activity_window"))
      if !n.is_a?(Integer) || n < 1 || n > 3600
        errors << "metrics.tps_log.activity_window must be 1..3600 seconds (got #{n.inspect})"
      end
    end
    if (n = config.dig("metrics", "tps_log", "eval_window"))
      if !n.is_a?(Integer) || n < 1 || n > 86_400
        errors << "metrics.tps_log.eval_window must be 1..86400 seconds (got #{n.inspect})"
      end
    end
    if (n = config.dig("metrics", "tps_log", "min_tokens"))
      if !n.is_a?(Integer) || n < 0 || n > 1_000_000
        errors << "metrics.tps_log.min_tokens must be 0..1000000 (got #{n.inspect})"
      end
    end

    [errors, warnings]
  end

  # Header values may be any YAML scalar — strings, numbers, booleans, and
  # Date/Time (e.g. an unquoted `anthropic-version: 2023-06-01`). They are
  # stringified when the upstream request is built. nil and containers
  # (Hash/Array) are rejected.
  def self.validate_headers(headers, where)
    return [] if headers.nil?
    return ["#{where} headers must be a mapping of header name to value"] unless headers.is_a?(Hash)
    headers.each_with_object([]) do |(hk, hv), errs|
      scalar = hv.is_a?(String) || hv.is_a?(Numeric) || hv == true || hv == false ||
        hv.is_a?(Date) || hv.is_a?(Time) || hv.is_a?(Symbol)
      errs << "#{where} header '#{hk}' value must be a scalar" unless scalar
    end
  end

  def self.warn_protected_headers(headers, where)
    return [] unless headers.is_a?(Hash)
    headers.keys
      .select { |hk| PROTECTED_HEADER_NAMES.include?(hk.to_s.downcase) }
      .map { |hk| "#{where} header '#{hk}' is managed by the proxy and will be ignored" }
  end

  private_class_method :run_checks, :validate_headers, :warn_protected_headers
end
