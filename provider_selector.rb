# frozen_string_literal: true

class ProviderSelector
  TTFT_SATURATION = 4.0
  TPS_REFERENCE = 100.0
  TTFT_WEIGHT = 0.5
  TPS_WEIGHT = 0.5
  DEFAULT_SAMPLE_WINDOW = 180
  MAX_SAMPLES = 100
  MIN_SAMPLES = 2
  # Samples below this token count are excluded from median/p90 computation.
  # Short requests (5-15 tokens) produce TPS values dominated by TTFT/prefill
  # time, not decode throughput — they're noise that inflates the percentiles.
  # The time-weighted aggregate already limits their influence; this fixes
  # the percentile computation, which treats every sample equally.
  PERCENTILE_MIN_TOKENS = 50
  HYSTERESIS = 0.1

  CIRCUIT_FAILURE_THRESHOLD = 3
  CIRCUIT_COOLDOWN = 60

  # Finite stand-in for non-finite TTFT samples. Probe timeout/error paths
  # report Float::INFINITY as a "very bad" TTFT; stashing that into the
  # sample pool poisons the rolling average (Infinity/10 == Infinity),
  # breaks JSON serialization in /v1/health/detail and StatePersistence.save
  # (JSON::GeneratorError: Infinity not allowed in JSON), and scores 0
  # anyway. A large finite penalty keeps the "this provider is currently
  # terrible" signal without the collateral damage.
  FAILED_PROBE_TTFT = 30.0

  CircuitState = Struct.new(:failures, :opened_at, keyword_init: true)
  QuotaPause = Struct.new(:paused_until, :reason, keyword_init: true)

  attr_reader :providers
  CONFIG_LOCK = Mutex.new

  def self.config_path
    defined?(ConfigStore) ? ConfigStore.config_path : File.join(__dir__, "config", "config.yaml")
  end

  def self.persist_active_provider(model_name, provider_index, logger: nil)
    CONFIG_LOCK.synchronize do
      raw = defined?(ConfigStore) ? ConfigStore.load_yaml_file(config_path) : YAML.safe_load_file(config_path, permitted_classes: [Symbol, Date, Time])
      model_entry = raw["models"].find { |m| m["name"] == model_name }
      return unless model_entry && model_entry["providers"]
      return unless provider_index.between?(0, model_entry["providers"].size - 1)

      model_entry["providers"].each { |p| p.delete("primary") }
      model_entry["providers"][provider_index]["primary"] = true

      yaml_content = YAML.dump(raw)
      # Compute the hash of the exact content being written so the config
      # watcher can recognise our own write and skip the reload. Capturing
      # the pre-write file hash (the old approach) never matched the
      # post-write file hash, causing a spurious reload on every write.
      ConfigWatcher.expecting_write!(yaml_content) if defined?(ConfigWatcher)
      # Preserve the original file's permissions: config.yaml holds provider
      # API keys and is often created 0600. Creating the temp file with the
      # default umask would widen it to 0644 on the rename. Fall back to 0600
      # (owner-only) when the existing file can't be stat'd.
      mode = begin
        File.stat(config_path).mode & 0o777
      rescue SystemCallError
        0o600
      end
      tmp = "#{config_path}.tmp.#{Process.pid}"
      begin
        File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, mode) do |f|
          # Narrow a pre-existing temp file (e.g. left at 0644 by an earlier
          # failed rename under the same PID) before writing secrets into it.
          f.chmod(mode)
          f.write(yaml_content)
          f.fsync
        end
        File.chmod(mode, tmp)
        File.rename(tmp, config_path)
      rescue
        begin
          File.delete(tmp) if File.exist?(tmp)
        rescue SystemCallError
          nil
        end
        raise
      end
    end
  rescue => e
    msg = "[#{model_name}] Failed to persist active provider: #{e.class}: #{e.message}"
    logger&.warn(msg)
    warn(msg) if logger.nil?
    nil
  end

  def initialize(model_name, providers, model_config:, sample_window: DEFAULT_SAMPLE_WINDOW,
    circuit_failure_threshold: CIRCUIT_FAILURE_THRESHOLD, circuit_cooldown: CIRCUIT_COOLDOWN)
    @model_name = model_name
    @providers = providers
    # State maps are keyed per provider ENTRY. When a model lists the same
    # provider name twice (e.g. two upstream model IDs behind one account),
    # a bare name would conflate their samples, circuits and quota pauses,
    # so duplicate names get a name+model key. Unique names keep the plain
    # provider-name key so state files, logs and tests stay stable.
    name_counts = Hash.new(0)
    providers.each { |p| name_counts[p["provider"]] += 1 }
    @keys = providers.map { |p| (name_counts[p["provider"]] > 1) ? "#{p["provider"]}\u0000#{p["model"]}" : p["provider"] }
    @key_by_pair = {}
    providers.each_with_index { |p, i| @key_by_pair[[p["provider"], p["model"]]] = @keys[i] }
    @active_index = find_initial_active_index(model_config)
    @request_count = 0
    @samples = {}
    @lock = Mutex.new
    @probing = false
    @cached_ordered = nil
    @cached_auto_switch = nil
    @sample_window = sample_window
    @circuit_failure_threshold = circuit_failure_threshold
    @circuit_cooldown = circuit_cooldown
    @circuits = @keys.each_with_object({}) { |k, h| h[k] = CircuitState.new(failures: 0, opened_at: nil) }
    @quota_pauses = @keys.each_with_object({}) { |k, h| h[k] = QuotaPause.new(paused_until: nil, reason: nil) }
    @error_counts = @keys.each_with_object({}) { |k, h| h[k] = 0 }
    @total_requests = @keys.each_with_object({}) { |k, h| h[k] = 0 }
    @last_success_at = @keys.each_with_object({}) { |k, h| h[k] = nil }
    @model_config = model_config
    @written_primary_key = nil
  end

  # Resolves a provider entry (its config hash) or a bare provider name to
  # the entry's state key. Prefer passing the provider config hash — a bare
  # name resolves to the first matching entry when a model lists the same
  # provider twice.
  def state_key(provider_or_name)
    if provider_or_name.is_a?(Hash)
      return @key_by_pair[[provider_or_name["provider"], provider_or_name["model"]]] || provider_or_name["provider"]
    end
    return provider_or_name if @circuits.key?(provider_or_name)
    idx = @providers.index { |p| p["provider"] == provider_or_name }
    idx ? @keys[idx] : provider_or_name
  end

  def active_provider_name
    @lock.synchronize { @providers[@active_index]["provider"] }
  end

  def ordered_providers(auto_switch: true)
    @lock.synchronize do
      # The cached order depends on auto_switch (sorted by score vs config
      # order) and on circuit/quota state, so rebuild when either changes or
      # when a circuit/quota exclusion has expired since the cache was built.
      if @cached_ordered && (@cached_auto_switch != auto_switch || cached_exclusions_expired?(Time.now.to_f))
        @cached_ordered = nil
      end
      unless @cached_ordered
        @cached_ordered = build_ordered_providers(auto_switch)
        @cached_auto_switch = auto_switch
      end
      @cached_ordered
    end
  end

  # CALLER MUST HOLD @lock.
  def cached_exclusions_expired?(now)
    @circuits.any? { |_, c| c.opened_at && now - c.opened_at > @circuit_cooldown } ||
      @quota_pauses.any? { |_, qp| qp.paused_until && now >= qp.paused_until }
  end

  # CALLER MUST HOLD @lock. Builds the provider order for the given
  # auto_switch mode (active first; others in config order or by score).
  def build_ordered_providers(auto_switch)
    entries = @providers.each_with_index.map { |p, i| [p, @keys[i]] }
    active = entries[@active_index]
    if check_circuit_open(active[1]) || check_quota_paused(active[1])
      available = entries.reject { |_, k| check_circuit_open(k) || check_quota_paused(k) }
      available = available.sort_by { |_, k| -score_provider(k) } if auto_switch && available.length > 1
      if available.empty?
        # Last resort: every provider is circuit-broken or quota-paused, but
        # there is no alternative. Return all providers (active first) so the
        # request loop keeps retrying instead of aborting with "No providers
        # available". Circuit/quota state is still tracked; this only avoids a
        # hard stop when there is nothing to fall back to.
        entries.rotate(@active_index).map(&:first)
      else
        available.map(&:first)
      end
    else
      others = entries.reject.with_index { |_, i| i == @active_index }
        .reject { |_, k| check_circuit_open(k) }
        .reject { |_, k| check_quota_paused(k) }
      others = others.sort_by { |_, k| -score_provider(k) } if auto_switch && others.length > 1
      [active.first, *others.map(&:first)]
    end
  end

  def record_and_maybe_probe(request_count)
    should_probe = false
    @lock.synchronize do
      @request_count += 1
      should_probe = @request_count >= request_count && !@probing && @providers.length > 1
      if should_probe
        @probing = true
        @request_count = 0
      end
    end
    should_probe
  end

  def probe_finished
    @lock.synchronize do
      @probing = false
      @cached_ordered = nil
    end
  end

  def update_metrics(provider_name, ttft, tps, tokens: nil)
    return unless ttft
    key = state_key(provider_name)
    # Non-finite values (probe timeout/error reports Float::INFINITY) are
    # clamped to a finite penalty — see FAILED_PROBE_TTFT.
    ttft_v = ttft.to_f
    ttft_v = FAILED_PROBE_TTFT unless ttft_v.finite?
    tps_v = tps&.to_f
    tps_v = nil unless tps_v.nil? || tps_v.finite?
    @lock.synchronize do
      now = Time.now.to_f
      samples = (@samples[key] ||= [])
      prune_stale_samples!(samples, now)
      sample = {ttft: ttft_v, timestamp: now}
      sample[:tps] = tps_v if tps_v
      sample[:tokens] = tokens.to_i if tokens && tokens.to_i > 0
      samples << sample
      samples.shift if samples.length > MAX_SAMPLES
      @cached_ordered = nil
    end
  end

  def evaluate_and_select(logger, auto_switch: true)
    switch_info = nil

    @lock.synchronize do
      scored = @providers.each_with_index.map do |p, i|
        key = @keys[i]
        next nil if check_quota_paused(key)
        # Never switch active to a circuit-broken provider — it is failing
        # right now regardless of how good its historical samples look.
        next nil if check_circuit_open(key)
        avg = average_metrics(key)
        next nil unless avg && avg[:sample_count] >= MIN_SAMPLES
        [i, avg]
      end.compact

      return if scored.empty?

      best_index, best_avg = scored.max_by { |_, avg| score_from_avg(avg) }
      active_avg = average_metrics(@keys[@active_index])

      if best_index != @active_index
        if active_avg && active_avg[:sample_count] >= MIN_SAMPLES
          active_score = score_from_avg(active_avg)
          best_score = score_from_avg(best_avg)
          return unless best_score > active_score * (1.0 + HYSTERESIS)
        end

        old_name = @providers[@active_index]["provider"]
        new_name = @providers[best_index]["provider"]

        if auto_switch
          @active_index = best_index
          @cached_ordered = nil
          switch_info = {new_name: new_name, old_name: old_name, best_avg: best_avg, active_avg: active_avg}
        else
          logger.info("[#{@model_name}] Suggest switch to #{new_name} (avg_ttft=#{best_avg[:avg_ttft].round(3)}s, avg_tps=#{best_avg[:avg_tps].round(1)}, n=#{best_avg[:sample_count]}) from #{old_name} (avg_ttft=#{active_avg&.dig(:avg_ttft)&.round(3)}s, avg_tps=#{active_avg&.dig(:avg_tps)&.round(1)}, n=#{active_avg&.dig(:sample_count)})")
        end
      end
    end

    # Log and persist OUTSIDE the lock to avoid self-deadlock:
    # StatePersistence.save → build_state → to_state re-acquires @lock.
    if switch_info
      sa = switch_info[:active_avg]
      logger.info("[#{@model_name}] Switched to #{switch_info[:new_name]} (avg_ttft=#{switch_info[:best_avg][:avg_ttft].round(3)}s, avg_tps=#{switch_info[:best_avg][:avg_tps].round(1)}, n=#{switch_info[:best_avg][:sample_count]}) from #{switch_info[:old_name]} (avg_ttft=#{sa&.dig(:avg_ttft)&.round(3)}s, avg_tps=#{sa&.dig(:avg_tps)&.round(1)}, n=#{sa&.dig(:sample_count)})")
      StatePersistence.save(logger: logger) if defined?(StatePersistence)
    end
  end

  def persist_active_index(logger: nil)
    auto_switch, idx, key = @lock.synchronize do
      [@model_config&.dig("auto_switch") == true, @active_index, @keys[@active_index]]
    end
    return unless auto_switch
    written = self.class.persist_active_provider(@model_name, idx, logger: logger)
    @lock.synchronize { @written_primary_key = key } if written
    written
  end

  def record_failure(provider_name)
    key = state_key(provider_name)
    @lock.synchronize do
      @error_counts[key] = (@error_counts[key] || 0) + 1
      circuit = @circuits[key]
      return unless circuit
      circuit.failures += 1
      # Only open the circuit (and stamp opened_at) on the first crossing of
      # the threshold — not on every subsequent failure, which would reset
      # the cooldown timer and keep the circuit open indefinitely under
      # sustained failures.
      if circuit.failures >= @circuit_failure_threshold && !circuit.opened_at
        circuit.opened_at = Time.now.to_f
        @cached_ordered = nil
      end
    end
  end

  def quota_pause!(provider_name, paused_until, reason: nil)
    key = state_key(provider_name)
    @lock.synchronize do
      qp = @quota_pauses[key]
      return unless qp
      # Only update the reason if the new pause extends the existing one —
      # a shorter pause shouldn't overwrite the reason from a longer pause.
      if reason && paused_until >= (qp.paused_until || 0)
        qp.reason = reason
      end
      qp.paused_until = [qp.paused_until || 0, paused_until].max
      @cached_ordered = nil
    end
  end

  def quota_paused?(provider_name)
    key = state_key(provider_name)
    @lock.synchronize { check_quota_paused(key) }
  end

  # Public: ProbeManager checks this before launching probe threads.
  # Mutates circuit state (auto-closes after cooldown) — the lock is taken here.
  def circuit_open?(provider_name)
    key = state_key(provider_name)
    @lock.synchronize { check_circuit_open(key) }
  end

  def clear_quota_pause(provider_name)
    key = state_key(provider_name)
    @lock.synchronize do
      qp = @quota_pauses[key]
      return unless qp
      qp.paused_until = nil
      qp.reason = nil
      @cached_ordered = nil
    end
  end

  def record_success(provider_name)
    key = state_key(provider_name)
    @lock.synchronize do
      @total_requests[key] = (@total_requests[key] || 0) + 1
      @last_success_at[key] = Time.now.to_f
      circuit = @circuits[key]
      return unless circuit
      # Invalidate cache if the circuit was open — it's now closed.
      if circuit.opened_at
        @cached_ordered = nil
      end
      circuit.failures = 0
      circuit.opened_at = nil
    end
  end

  def realign_active_index!(model_config)
    new_idx = find_initial_active_index(model_config)
    @lock.synchronize do
      # Track the latest model config so persist_active_index sees current
      # auto_switch settings after a hot-reload, not boot-time values.
      @model_config = model_config
      # The config now carries the primary written by the last shutdown (or
      # the operator's edit), so the remembered write is stale.
      @written_primary_key = nil
      if new_idx != @active_index
        @active_index = new_idx
        @cached_ordered = nil
      end
    end
  end

  def other_providers
    @lock.synchronize { @providers.reject.with_index { |_, i| i == @active_index } }
  end

  def active_metrics
    @lock.synchronize do
      avg = average_metrics(@keys[@active_index])
      return nil unless avg
      {ttft: avg[:avg_ttft], tps: avg[:avg_tps], sample_count: avg[:sample_count]}
    end
  end

  # Aggregate TPS over a rolling window, computed as total tokens divided by
  # total generation time. Each sample's decode duration is derived as
  # tokens / tps, making this a time-weighted mean: a short burst contributes
  # only its brief generation time instead of skewing the result like an
  # equal-weight or token-weighted arithmetic mean would. The aggregate,
  # median, and p90 all derive from the same per-sample TPS value, so they
  # are directly comparable regardless of which server-side timing source
  # (Groq decode-only, Fireworks generation timing, tokens_per_second, vLLM
  # energy decode window, or the arrival-window fallback) produced it.
  #
  # Median and p90 exclude samples below PERCENTILE_MIN_TOKENS — short
  # requests produce TPS values dominated by TTFT/prefill time rather than
  # decode throughput, which distorts the percentiles.
  # Returns nil when there are no usable samples.
  def rolling_tps(provider_name, window: 60)
    key = state_key(provider_name)
    @lock.synchronize do
      now = Time.now.to_f
      cutoff = now - window
      samples = (@samples[key] || []).select { |s| s[:timestamp] >= cutoff }
      next nil if samples.empty?

      # Percentiles computed only from samples with enough tokens that
      # the TPS value reflects decode throughput, not TTFT noise.
      percentile_samples = samples.select { |s| s[:tps] && (s[:tokens] || 0) >= PERCENTILE_MIN_TOKENS }
      tps_values = percentile_samples.filter_map { |s| s[:tps] }.sort
      median = percentile(tps_values, 0.5)
      p90 = percentile(tps_values, 0.9)

      aggregate = aggregate_tps(samples)

      total_tokens = samples.sum { |s| s[:tokens] || 0 }
      {aggregate: aggregate&.round(1), median: median&.round(1), p90: p90&.round(1),
       n: samples.length, total_tokens: total_tokens}
    end
  end

  # True if a provider has recorded at least one sample within the last
  # `window` seconds. Used by the periodic TPS logger to suppress idle
  # providers so the log isn't flooded with no-op lines.
  def tps_active?(provider_name, window: 10)
    key = state_key(provider_name)
    @lock.synchronize do
      cutoff = Time.now.to_f - window
      (@samples[key] || []).any? { |s| s[:timestamp] >= cutoff }
    end
  end

  def circuit_states
    @lock.synchronize do
      @circuits.transform_values do |c|
        {failures: c.failures, open: !c.opened_at.nil?}
      end
    end
  end

  def provider_stats
    @lock.synchronize do
      now = Time.now.to_f
      @providers.each_with_index.each_with_object({}) do |(p, i), h|
        key = @keys[i]
        name = p["provider"]
        last = @last_success_at[key]
        qp = @quota_pauses[key]
        h[name] = {
          errors: @error_counts[key] || 0,
          successes: @total_requests[key] || 0,
          circuit_open: !@circuits[key]&.opened_at.nil?,
          last_success_at: last ? Time.at(last).iso8601 : nil,
          last_success_age_seconds: last ? (now - last).round(1) : nil,
          quota_paused: qp&.paused_until ? now < qp.paused_until : false,
          quota_pause_until: qp&.paused_until ? Time.at(qp.paused_until).iso8601 : nil,
          quota_pause_reason: qp&.reason
        }
      end
    end
  end

  def to_state
    @lock.synchronize do
      {
        active_provider: @providers[@active_index]["provider"],
        active_key: @keys[@active_index],
        config_primary: @written_primary_key || @keys[find_initial_active_index(@model_config)],
        config_auto_switch: @model_config&.dig("auto_switch") == true,
        samples: @samples.transform_values do |arr|
          arr.map { |s| sample_to_hash(s) }
        end,
        circuits: @circuits.transform_values do |c|
          {"failures" => c.failures, "opened_at" => c.opened_at}
        end,
        quota_pauses: @quota_pauses.transform_values do |qp|
          {"paused_until" => qp.paused_until, "reason" => qp.reason}
        end,
        request_count: @request_count
      }
    end
  end

  def restore_state!(state)
    @lock.synchronize do
      now = Time.now.to_f
      if state.key?("active_provider")
        current_primary = @keys[find_initial_active_index(@model_config)]
        current_auto_switch = @model_config&.dig("auto_switch") == true
        saved_primary = state["config_primary"]
        saved_auto_switch = state.key?("config_auto_switch") ? state["config_auto_switch"] == true : current_auto_switch
        # Only overlay the saved selection while the operator's primary flag
        # and auto_switch mode are unchanged. If either moved while the proxy
        # was stopped, the edit wins; an unchanged config still recovers the
        # saved selection after a crash. State files written before
        # config_primary existed are not restored: main always booted the
        # config primary, so those files never restored a switch.
        if saved_primary == current_primary && saved_auto_switch == current_auto_switch
          idx = nil
          if state["active_key"]
            key_idx = @keys.index(state["active_key"])
            idx = key_idx if key_idx
          end
          if idx.nil?
            name = state["active_provider"]
            matches = @providers.each_index.select { |i| @providers[i]["provider"] == name }
            idx = matches.first if matches.size == 1
          end
          if idx
            @active_index = idx
            @cached_ordered = nil
          end
        end
      end

      # Persisted state may use bare provider-name keys while this selector
      # uses name+model keys (or vice versa after a config change), so
      # resolve each saved key through state_key before matching.
      if state["samples"].is_a?(Hash)
        state["samples"].each do |p_name, arr|
          next unless arr.is_a?(Array)
          key = state_key(p_name)
          next unless @circuits.key?(key)
          restored = arr.filter_map { |h| hash_to_sample(h, now) }
          @samples[key] = restored unless restored.empty?
        end
      end

      if state["circuits"].is_a?(Hash)
        state["circuits"].each do |p_name, c|
          next unless c.is_a?(Hash)
          key = state_key(p_name)
          next unless @circuits.key?(key)
          circuit = @circuits[key]
          circuit.failures = begin
            Integer(c["failures"])
          rescue ArgumentError, TypeError
            0
          end
          opened_at = c["opened_at"]
          if opened_at && now - opened_at.to_f > @circuit_cooldown
            circuit.opened_at = nil
            circuit.failures = 0
          else
            circuit.opened_at = opened_at&.to_f
          end
        end
      end

      if state["request_count"]
        @request_count = begin
          Integer(state["request_count"])
        rescue ArgumentError, TypeError
          0
        end
      end

      if (qp_data = state["quota_pauses"] || state[:quota_pauses]).is_a?(Hash)
        qp_data.each do |p_name, qp|
          next unless qp.is_a?(Hash)
          key = state_key(p_name)
          next unless @quota_pauses.key?(key)
          paused_until = (qp["paused_until"] || qp[:paused_until])&.to_f
          reason = qp["reason"] || qp[:reason]
          next unless paused_until && paused_until > now
          @quota_pauses[key] = QuotaPause.new(paused_until: paused_until, reason: reason)
        end
      end

      @cached_ordered = nil
    end
  end

  private

  def sample_to_hash(sample)
    h = {"ttft" => sample[:ttft], "ts" => sample[:timestamp]}
    h["tps"] = sample[:tps] if sample[:tps]
    h["tokens"] = sample[:tokens] if sample[:tokens]
    h
  end

  def hash_to_sample(hash, now)
    return nil unless hash.is_a?(Hash) && hash["ttft"] && hash["ts"]
    ts = hash["ts"].to_f
    return nil if now - ts > @sample_window
    ttft = hash["ttft"].to_f
    ttft = FAILED_PROBE_TTFT unless ttft.finite?
    sample = {ttft: ttft, timestamp: ts}
    tps = hash["tps"]&.to_f
    sample[:tps] = tps if tps&.finite?
    sample[:tokens] = hash["tokens"].to_i if hash["tokens"]
    sample
  end

  # CALLER MUST HOLD @lock. Auto-expires circuits past cooldown.
  def check_circuit_open(key)
    circuit = @circuits[key]
    return false unless circuit&.opened_at
    now = Time.now.to_f
    if now - circuit.opened_at > @circuit_cooldown
      circuit.opened_at = nil
      circuit.failures = 0
      @cached_ordered = nil
      false
    else
      true
    end
  end

  # CALLER MUST HOLD @lock. Auto-expires past pauses.
  def check_quota_paused(key)
    qp = @quota_pauses[key]
    return false unless qp&.paused_until
    now = Time.now.to_f
    if now >= qp.paused_until
      qp.paused_until = nil
      qp.reason = nil
      @cached_ordered = nil
      false
    else
      true
    end
  end

  def find_initial_active_index(model_config)
    return 0 unless model_config && model_config["providers"]
    idx = model_config["providers"].index { |p| p["primary"] == true }
    idx || 0
  end

  def prune_stale_samples!(samples, now)
    samples.delete_if { |s| now - s[:timestamp] > @sample_window }
  end

  def average_metrics(key)
    samples = @samples[key]
    return nil unless samples && !samples.empty?
    n = samples.length
    avg_ttft = samples.sum { |s| s[:ttft] } / n
    tps_samples = samples.select { |s| s[:tps] }
    if tps_samples.empty?
      avg_tps = 0.0
    else
      weighted = aggregate_tps(tps_samples)
      avg_tps = weighted || tps_samples.sum { |s| s[:tps] } / tps_samples.length
    end
    {avg_ttft: avg_ttft, avg_tps: avg_tps, sample_count: n}
  end

  # Total tokens divided by total generation time across samples. This
  # estimates effective throughput over the window and keeps a short
  # high-TPS burst from outweighing its brief duration. Returns nil when no
  # sample has both tps and tokens.
  def aggregate_tps(samples)
    usable = samples.filter_map do |s|
      next unless s[:tps] && s[:tps] > 0 && s[:tokens] && s[:tokens] > 0
      [s[:tokens].to_f, s[:tokens].to_f / s[:tps]]
    end
    return nil if usable.empty?
    total_time = usable.sum { |_tokens, duration| duration }
    return nil unless total_time > 0
    usable.sum { |tokens, _duration| tokens } / total_time
  end

  def score_provider(key)
    avg = average_metrics(key)
    score_from_avg(avg)
  end

  def score_from_avg(avg)
    return -Float::INFINITY unless avg
    ttft = avg[:avg_ttft]
    tps = avg[:avg_tps] || 0

    ttft_score = (ttft > 0) ? [TTFT_SATURATION / ttft, 1.0].min : 0

    tps_score = [tps / TPS_REFERENCE, 3.0].min

    ttft_score * TTFT_WEIGHT + tps_score * TPS_WEIGHT
  end

  # Nearest-rank percentile of a pre-sorted array. Returns nil for empty
  # input. Uses ceil(n*p) so P50 of [1,2,3] picks index 1 (value 2), and
  # P90 of a 10-element array picks index 8 — conservative with small n.
  def percentile(sorted_values, p)
    return nil if sorted_values.empty?
    n = sorted_values.length
    rank = (n * p).ceil
    rank = 1 if rank < 1
    rank = n if rank > n
    sorted_values[rank - 1]
  end
end
