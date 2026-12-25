#!/usr/bin/env ruby
# frozen_string_literal: true

require "sinatra/base"
require "rack/utils"
require "json"
require "yaml"
require "net/http"
require "uri"
require "logger"
require "securerandom"
require_relative "lib/streaming"
require_relative "lib/http_support"
require_relative "lib/config_validator"
require_relative "lib/config_store"
require_relative "lib/config_watcher"
require_relative "lib/state_persistence"
require_relative "lib/probe_manager"
require_relative "lib/request_handler"
require_relative "lib/metrics"
require_relative "lib/tps_reporter"
require_relative "lib/request_helpers"
require_relative "provider_selector"
require_relative "lib/routes/completions"
require_relative "lib/routes/admin"

CONFIG_PATH = ENV.fetch("CONFIG_FILE", File.join(__dir__, "config", "config.yaml"))

def self.load_raw_config!(path)
  raw = ConfigStore.load_yaml_file(path)
  unless raw.is_a?(Hash)
    warn("[BOOT] Config file at #{path} is empty or not a YAML mapping.")
    exit(78) # EX_CONFIG
  end
  raw
rescue Errno::ENOENT
  warn("[BOOT] Config file not found at #{path}.")
  warn("[BOOT] Set CONFIG_FILE or copy config/config.yaml.example to #{path} and edit it.")
  exit(78) # EX_CONFIG
rescue Errno::EACCES => e
  warn("[BOOT] Cannot read config file at #{path}: #{e.message}")
  exit(78)
rescue Psych::SyntaxError, Psych::DisallowedClass => e
  warn("[BOOT] Config file at #{path} has invalid YAML: #{e.message}")
  exit(78)
rescue => e
  warn("[BOOT] Failed to load config file at #{path}: #{e.class}: #{e.message}")
  exit(78)
end

RAW_CONFIG = load_raw_config!(CONFIG_PATH)

BOOT_LOGGER = Logger.new($stdout)
LOG_LEVELS = {
  "debug" => Logger::DEBUG,
  "info" => Logger::INFO,
  "warn" => Logger::WARN,
  "error" => Logger::ERROR
}.freeze
# Read logging settings defensively before validation runs: a scalar `logging:`
# would otherwise raise NoMethodError/TypeError here instead of producing the
# validator's "'logging' must be a mapping" error.
LOGGING_CONFIG = RAW_CONFIG["logging"].is_a?(Hash) ? RAW_CONFIG["logging"] : {}
BOOT_LOGGER.level = LOG_LEVELS.fetch(LOGGING_CONFIG["level"], Logger::INFO)

BOOT_LOGGER.formatter = if LOGGING_CONFIG["format"] == "json"
  # JSON formatter: caller can pass a String (becomes `message` field) or a
  # Hash (fields spread into the JSON record). Thread-local request_id is
  # included automatically when set by the before-hook.
  proc do |severity, datetime, _progname, msg|
    record = {timestamp: datetime.iso8601, level: severity}
    rid = Thread.current[:request_id]
    record[:request_id] = rid if rid
    if msg.is_a?(Hash)
      record.merge!(msg)
    else
      record[:message] = msg.to_s
    end
    record.to_json + "\n"
  end
else
  proc do |severity, datetime, _progname, msg|
    if msg.is_a?(Hash)
      pairs = msg.map { |k, v| "#{k}=#{(v.is_a?(String) && v.include?(" ")) ? v.inspect : v}" }
      "[#{datetime.iso8601}] #{severity}: #{pairs.join(" ")}\n"
    else
      "[#{datetime.iso8601}] #{severity}: #{msg}\n"
    end
  end
end

class LLMProxy < Sinatra::Base
  helpers Streaming
  helpers HTTPSupport
  helpers RequestHandler
  helpers RequestHelpers

  set :logger, BOOT_LOGGER

  # Sinatra 4.1+ enables host authorization by default in development,
  # permitting only localhost/.test/IPs. The proxy is meant to be reachable
  # under any hostname (reverse proxies, Tailscale, custom DNS), so accept
  # every Host header here — request auth is enforced by auth.token, and the
  # unauthenticated mode host/origin guard lives in RequestHelpers.
  set :host_authorization, {permitted_hosts: []}

  ConfigStore.load!(RAW_CONFIG, logger: BOOT_LOGGER)
  ConfigStore.register_app!(self)

  if ENV.fetch("RACK_ENV", "development") == "production"
    unless ConfigStore.auth_token
      BOOT_LOGGER.error("[BOOT] auth.token must be set in production. Refusing to start.")
      exit(78)
    end
    if ConfigValidator.placeholder_token?(ConfigStore.auth_token)
      BOOT_LOGGER.error("[BOOT] auth.token is a placeholder or too short — generate a real secret with `openssl rand -hex 32`. Refusing to start in production.")
      exit(78)
    end
  elsif !ConfigStore.auth_token
    BOOT_LOGGER.warn("[BOOT] auth.token is not set — this proxy accepts unauthenticated requests. Set auth.token in config.yaml to protect it.")
  end

  begin
    StatePersistence.restore!(logger: BOOT_LOGGER)
  rescue => e
    BOOT_LOGGER.warn("State restoration failed (starting fresh): #{e.class}: #{e.message}")
  end

  before do
    begin_request!
    settings.logger.info("[#{@request_id}] #{request.request_method} #{request.path} from #{@client_ip}")

    if HTTPSupport.shutting_down?
      halt json_error(status: 503, message: "Server is shutting down", type: "server_error")
    end
    HTTPSupport.in_flight_increment!
    @in_flight_counted = true

    authorize_request!
  end

  # Finalises request accounting exactly once. Called from the `after`
  # filter for normal requests, and from the stream block's ensure for
  # streaming ones — Sinatra's stream block runs lazily during response-body
  # iteration, i.e. AFTER the after-filters, so accounting it there keeps
  # in_flight covering the whole stream and the duration metric honest.
  def finalize_request!
    return if @finalized
    @finalized = true
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @request_start
    settings.logger.info("[#{@request_id}] Completed #{response.status} in #{elapsed.round(3)}s")
    Metrics.increment(:requests_total, labels: {status: response.status})
    Metrics.observe(:request_duration_seconds, elapsed)
    Thread.current[:request_id] = nil
    # Only decrement what was incremented: requests halted before the
    # in-flight increment (shutdown 503s) must not drive the counter below
    # zero, which would stall the graceful-shutdown drain loop past its
    # deadline (it only breaks on exactly 0).
    HTTPSupport.in_flight_decrement! if @in_flight_counted
    @in_flight_counted = false
  end

  after do
    finalize_request! unless @stream_deferred
  end

  register Routes::Completions
  register Routes::Admin

  # Scope to Sinatra::NotFound (raised when no route matches) so that
  # route-level `halt json_error(status: 404, ...)` keeps its specific
  # message instead of being overridden by this generic handler.
  error Sinatra::NotFound do
    json_error(status: 404, message: "Not Found", detail: request.path, type: "not_found")
  end

  error do
    e = env["sinatra.error"]
    settings.logger.error("[#{@request_id}] Unhandled error: #{e.class}: #{e.message}")
    if e.backtrace
      settings.logger.error(e.backtrace.first(20).join("\n"))
      settings.logger.debug(e.backtrace.join("\n"))
    end
    json_error(status: 500, message: "Internal server error", detail: "request_id=#{@request_id}", type: "internal_error")
  end
end

HTTPSupport.prewarm_connections!(ConfigStore.config, ConfigStore.providers, LLMProxy.settings.logger, timeouts: ConfigStore.timeouts)
HTTPSupport.setup_graceful_shutdown!(LLMProxy.settings.logger, ConfigStore.selectors)

poll_interval = RAW_CONFIG.dig("performance", "config_poll_interval") || 2
ConfigWatcher.start!(logger: LLMProxy.settings.logger, poll_interval: poll_interval) if poll_interval > 0

TpsReporter.start!(logger: LLMProxy.settings.logger,
  interval: ConfigStore.tps_log_interval,
  activity_window: ConfigStore.tps_log_activity_window,
  eval_window: ConfigStore.tps_log_eval_window,
  min_tokens: ConfigStore.tps_log_min_tokens)

LLMProxy.run! if __FILE__ == $PROGRAM_NAME
