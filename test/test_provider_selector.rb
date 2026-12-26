# frozen_string_literal: true

require_relative "test_helper"

class TestProviderSelector < Minitest::Test
  def test_persist_active_provider_logs_failure
    require_relative "../lib/config_store"
    captured = []
    logger = Class.new(NullLogger) do
      define_method(:warn) { |m| captured << m }
    end.new

    # Force the YAML loader to raise.
    ConfigStore.singleton_class.class_eval do
      alias_method :__orig_load_yaml, :load_yaml_file
      define_method(:load_yaml_file) { |*_args| raise Errno::ENOENT, "stubbed" }
    end

    ProviderSelector.persist_active_provider("test-model", 0, logger: logger)

    refute_empty captured
    assert captured.first.include?("test-model"), "log must include model name: #{captured.inspect}"
    assert captured.first.include?("Errno::ENOENT"), "log must include exception class: #{captured.inspect}"
  ensure
    ConfigStore.singleton_class.class_eval do
      if method_defined?(:__orig_load_yaml) || private_method_defined?(:__orig_load_yaml)
        alias_method :load_yaml_file, :__orig_load_yaml
        remove_method :__orig_load_yaml
      end
    end
  end

  def test_provider_stats_tracks_last_success_at
    selector
    @selector.record_success("prov_a")
    sleep(0.01)
    @selector.record_success("prov_a")

    stats = @selector.provider_stats["prov_a"]
    refute_nil stats[:last_success_at], "last_success_at must be set"
    assert stats[:last_success_age_seconds] >= 0
    assert stats[:last_success_age_seconds] < 5, "should be fresh, got #{stats[:last_success_age_seconds]}"

    # Provider that's never succeeded gets nil
    other = @selector.provider_stats["prov_b"]
    assert_nil other[:last_success_at]
    assert_nil other[:last_success_age_seconds]
  end

  def setup
    @providers = [
      {"provider" => "prov_a", "model" => "m-a", "base_url" => "https://a.example.com/v1", "api_key" => "ka"}.freeze,
      {"provider" => "prov_b", "model" => "m-b", "base_url" => "https://b.example.com/v1", "api_key" => "kb"}.freeze
    ].freeze
    @model_config = {"name" => "test-model", "providers" => [
      {"provider" => "prov_a", "model" => "m-a", "primary" => true},
      {"provider" => "prov_b", "model" => "m-b"}
    ]}
  end

  def selector
    @selector ||= ProviderSelector.new("test-model", @providers, model_config: @model_config)
  end

  def test_initial_active_index_from_primary
    assert_equal 0, selector.instance_variable_get(:@active_index)
  end

  def test_initial_active_index_without_primary
    config = {"name" => "t", "providers" => [
      {"provider" => "prov_a", "model" => "m-a"},
      {"provider" => "prov_b", "model" => "m-b"}
    ]}
    s = ProviderSelector.new("t", @providers, model_config: config)
    assert_equal 0, s.instance_variable_get(:@active_index)
  end

  def test_active_provider_name
    assert_equal "prov_a", selector.active_provider_name
  end

  def test_ordered_providers_returns_active_first
    ordered = selector.ordered_providers
    assert_equal "prov_a", ordered[0]["provider"]
  end

  def test_ordered_providers_cached
    ordered1 = selector.ordered_providers
    ordered2 = selector.ordered_providers
    assert_same ordered1, ordered2
  end

  def test_update_metrics_invalidates_cache
    ordered1 = selector.ordered_providers
    selector.update_metrics("prov_a", 1.0, 50.0)
    ordered2 = selector.ordered_providers
    refute_same ordered1, ordered2
  end

  def test_probe_finished_invalidates_cache
    ordered1 = selector.ordered_providers
    selector.probe_finished
    ordered2 = selector.ordered_providers
    refute_same ordered1, ordered2
  end

  def test_score_from_avg_ttft_saturation
    avg = {avg_ttft: 2.0, avg_tps: 100.0, sample_count: 5}
    score = selector.send(:score_from_avg, avg)
    ttft_score = [4.0 / 2.0, 1.0].min
    tps_score = [100.0 / 100.0, 3.0].min
    expected = ttft_score * 0.5 + tps_score * 0.5
    assert_in_delta expected, score, 0.001
  end

  def test_score_from_avg_ttft_cap
    avg = {avg_ttft: 1.0, avg_tps: 50.0, sample_count: 3}
    score = selector.send(:score_from_avg, avg)
    ttft_score = 1.0
    tps_score = [50.0 / 100.0, 3.0].min
    expected = ttft_score * 0.5 + tps_score * 0.5
    assert_in_delta expected, score, 0.001
  end

  def test_score_from_avg_nil_returns_neg_infinity
    score = selector.send(:score_from_avg, nil)
    assert_equal(-Float::INFINITY, score)
  end

  def test_score_from_avg_tps_cap
    avg = {avg_ttft: 4.0, avg_tps: 500.0, sample_count: 5}
    score = selector.send(:score_from_avg, avg)
    tps_score = [500.0 / 100.0, 3.0].min
    assert_equal 3.0, tps_score
    expected = 1.0 * 0.5 + 3.0 * 0.5
    assert_in_delta expected, score, 0.001
  end

  def test_average_metrics_time_weighted_tps
    # 100-token request at 50 tps (2s) + 1000-token request at 80 tps (12.5s):
    # total tokens / total time = 1100 / 14.5 = 75.86
    selector.update_metrics("prov_a", 1.0, 50.0, tokens: 100)
    selector.update_metrics("prov_a", 1.0, 80.0, tokens: 1000)
    avg = selector.send(:average_metrics, "prov_a")
    assert_in_delta 75.9, avg[:avg_tps], 0.1
  end

  def test_average_metrics_short_high_tps_burst_does_not_skew_tps
    # 5-token burst at 5000 TPS (0.001s) must barely move a 1000-token
    # request at 50 TPS (20s): 1005 tokens / 20.001s = 50.2 TPS.
    selector.update_metrics("prov_a", 1.0, 5000.0, tokens: 5)
    selector.update_metrics("prov_a", 1.0, 50.0, tokens: 1000)
    avg = selector.send(:average_metrics, "prov_a")
    assert_in_delta 50.2, avg[:avg_tps], 0.1
  end

  def test_average_metrics_falls_back_to_arithmetic_mean_without_tokens
    selector.update_metrics("prov_a", 1.0, 50.0)
    selector.update_metrics("prov_a", 1.0, 80.0)
    avg = selector.send(:average_metrics, "prov_a")
    assert_in_delta 65.0, avg[:avg_tps], 0.1
  end

  def test_evaluate_and_select_switches_on_better_provider
    3.times { selector.update_metrics("prov_a", 5.0, 10.0) }
    3.times { selector.update_metrics("prov_b", 0.5, 150.0) }

    selector.evaluate_and_select(NullLogger.new, auto_switch: true)

    assert_equal 1, selector.instance_variable_get(:@active_index)
  end

  def test_evaluate_and_select_hysteresis_prevents_flapping
    3.times { selector.update_metrics("prov_a", 1.0, 100.0) }
    3.times { selector.update_metrics("prov_b", 0.9, 105.0) }

    selector.evaluate_and_select(NullLogger.new, auto_switch: true)

    assert_equal 0, selector.instance_variable_get(:@active_index)
  end

  def test_evaluate_and_select_no_switch_below_min_samples
    3.times { selector.update_metrics("prov_a", 5.0, 10.0) }
    selector.update_metrics("prov_b", 0.5, 150.0)

    selector.evaluate_and_select(NullLogger.new, auto_switch: true)

    assert_equal 0, selector.instance_variable_get(:@active_index)
  end

  def test_record_and_maybe_probe
    refute selector.record_and_maybe_probe(3)
    refute selector.record_and_maybe_probe(3)
    assert selector.record_and_maybe_probe(3)
    selector.probe_finished
    refute selector.record_and_maybe_probe(3)
  end

  def test_other_providers
    others = selector.other_providers
    assert_equal 1, others.length
    assert_equal "prov_b", others[0]["provider"]
  end

  def test_active_metrics
    selector.update_metrics("prov_a", 2.0, 80.0)
    selector.update_metrics("prov_a", 1.0, 90.0)
    metrics = selector.active_metrics
    assert_in_delta 1.5, metrics[:ttft], 0.01
    assert_in_delta 85.0, metrics[:tps], 0.01
    assert_equal 2, metrics[:sample_count]
  end

  def test_active_metrics_nil_when_no_data
    assert_nil selector.active_metrics
  end

  def test_persist_active_index_writes_primary_flag
    require_relative "../lib/config_store"
    mock_path = File.join(__dir__, "tmp_config_#{Process.pid}.yaml")

    begin
      # Config where provider 0 has primary and active index is 1.
      # auto_switch: true is required for persist_active_index to proceed.
      cfg = MOCK_CONFIG.merge(
        "models" => [{
          "name" => "test-model",
          "auto_switch" => true,
          "providers" => [
            {"provider" => "prov_a", "model" => "model-a", "primary" => true},
            {"provider" => "prov_b", "model" => "model-b"}
          ]
        }]
      )
      File.write(mock_path, YAML.dump(cfg))
      old_method = ProviderSelector.method(:config_path)
      ProviderSelector.define_singleton_method(:config_path) { mock_path }

      s = ProviderSelector.new("test-model", @providers, model_config: cfg["models"].first)
      # Force active index to 1 (prov_b) so persist should move primary.
      s.instance_variable_set(:@active_index, 1)
      s.persist_active_index

      raw = YAML.unsafe_load_file(mock_path)
      model = raw["models"].find { |m| m["name"] == "test-model" }
      refute model["providers"][0]["primary"], "old active provider should lose primary flag"
      assert model["providers"][1]["primary"], "new active provider should gain primary flag"
    ensure
      ProviderSelector.define_singleton_method(:config_path, old_method)
      File.delete(mock_path) if File.exist?(mock_path)
    end
  end

  def test_prune_stale_samples
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config, sample_window: 300)
    s.update_metrics("prov_a", 1.0, 50.0)
    samples = s.instance_variable_get(:@samples)["prov_a"]
    samples[0][:timestamp] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 700
    s.update_metrics("prov_a", 2.0, 60.0)
    samples = s.instance_variable_get(:@samples)["prov_a"]
    assert_equal 1, samples.length
  end

  def test_sample_window_configurable
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config, sample_window: 120)
    s.update_metrics("prov_a", 1.0, 50.0)
    samples = s.instance_variable_get(:@samples)["prov_a"]
    samples[0][:timestamp] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 200
    s.update_metrics("prov_a", 2.0, 60.0)
    samples = s.instance_variable_get(:@samples)["prov_a"]
    assert_equal 1, samples.length
  end

  def test_max_samples_enforced
    102.times { |i| selector.update_metrics("prov_a", 1.0, 50.0 + i) }
    samples = selector.instance_variable_get(:@samples)["prov_a"]
    assert_equal 100, samples.length
  end

  # --- circuit breaker cooldown tests ---

  def test_circuit_auto_closes_after_cooldown
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config,
      circuit_failure_threshold: 2, circuit_cooldown: 0.2)

    # Record failures to open circuit
    s.record_failure("prov_a")
    s.record_failure("prov_a")

    circuits = s.instance_variable_get(:@circuits)
    refute_nil circuits["prov_a"].opened_at, "circuit should be open after threshold failures"

    # Before cooldown expires, circuit_open? should return true
    assert s.send(:circuit_open?, "prov_a"), "circuit should be open before cooldown"

    # Wait for cooldown
    sleep 0.3

    # After cooldown, circuit should auto-close
    refute s.send(:circuit_open?, "prov_a"), "circuit should auto-close after cooldown"
    assert_equal 0, circuits["prov_a"].failures, "failures should reset after cooldown"
    assert_nil circuits["prov_a"].opened_at, "opened_at should be nil after cooldown"
  end

  def test_circuit_stays_open_before_cooldown
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config,
      circuit_failure_threshold: 2, circuit_cooldown: 60)

    s.record_failure("prov_a")
    s.record_failure("prov_a")

    assert s.send(:circuit_open?, "prov_a"), "circuit should be open"
    circuits = s.instance_variable_get(:@circuits)
    refute_nil circuits["prov_a"].opened_at
  end

  def test_circuit_open_returns_false_when_not_opened
    refute selector.send(:circuit_open?, "prov_a"), "circuit should not be open initially"
  end

  def test_record_failure_opens_circuit_at_threshold
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config,
      circuit_failure_threshold: 3, circuit_cooldown: 60)

    s.record_failure("prov_a")
    s.record_failure("prov_a")
    refute s.send(:circuit_open?, "prov_a"), "should not be open below threshold"

    s.record_failure("prov_a")
    assert s.send(:circuit_open?, "prov_a"), "should open at threshold"
  end

  def test_circuit_cooldown_resets_opened_at_to_nil
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config,
      circuit_failure_threshold: 1, circuit_cooldown: 0.1)

    s.record_failure("prov_a")
    assert s.send(:circuit_open?, "prov_a")

    sleep 0.2

    # check_circuit_open should reset the state
    result = s.send(:check_circuit_open, "prov_a")
    refute result
    circuits = s.instance_variable_get(:@circuits)
    assert_nil circuits["prov_a"].opened_at
    assert_equal 0, circuits["prov_a"].failures
  end

  # --- quota pause expiry tests ---

  def test_quota_pause_expires_after_duration
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config)
    now = Time.now.to_f

    # Set a quota pause that expires soon
    s.quota_pause!("prov_a", now + 0.2, reason: "rate limited")

    assert s.quota_paused?("prov_a"), "should be paused initially"

    sleep 0.3

    refute s.quota_paused?("prov_a"), "should not be paused after expiry"
  end

  def test_quota_pause_still_active_before_expiry
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config)
    now = Time.now.to_f

    s.quota_pause!("prov_a", now + 60, reason: "quota exceeded")

    assert s.quota_paused?("prov_a"), "should be paused before expiry"
    pauses = s.instance_variable_get(:@quota_pauses)
    refute_nil pauses["prov_a"].paused_until
    assert_equal "quota exceeded", pauses["prov_a"].reason
  end

  def test_check_quota_paused_returns_false_when_not_paused
    refute selector.send(:check_quota_paused, "prov_a"), "should not be paused initially"
  end

  def test_check_quota_paused_clears_expired_pause
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config)
    now = Time.now.to_f
    s.quota_pause!("prov_a", now + 0.1, reason: "test")

    sleep 0.2

    result = s.send(:check_quota_paused, "prov_a")
    refute result, "should return false after expiry"
    pauses = s.instance_variable_get(:@quota_pauses)
    assert_nil pauses["prov_a"].paused_until, "paused_until should be cleared"
    assert_nil pauses["prov_a"].reason, "reason should be cleared"
  end

  def test_quota_pause_does_not_expire_when_future
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config)
    now = Time.now.to_f
    s.quota_pause!("prov_b", now + 3600, reason: "long pause")

    result = s.send(:check_quota_paused, "prov_b")
    assert result, "should still be paused"
  end

  def test_ordered_providers_excludes_circuit_open
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config,
      circuit_failure_threshold: 1, circuit_cooldown: 60)

    # Open circuit for active provider (prov_a)
    s.record_failure("prov_a")

    ordered = s.ordered_providers
    refute ordered.any? { |p| p["provider"] == "prov_a" }, "circuit-open provider should be excluded"
    assert_equal "prov_b", ordered.first["provider"]
  end

  def test_ordered_providers_excludes_quota_paused
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config)
    now = Time.now.to_f

    # Pause the active provider
    s.quota_pause!("prov_a", now + 60, reason: "exhausted")

    ordered = s.ordered_providers
    refute ordered.any? { |p| p["provider"] == "prov_a" }, "quota-paused provider should be excluded"
    assert_equal "prov_b", ordered.first["provider"]
  end

  # Last resort: a single provider whose circuit is open is still returned
  # (no alternative to fall back to) so the request loop keeps retrying.
  def test_ordered_providers_last_resort_single_provider_circuit_open
    providers = [
      {"provider" => "solo", "model" => "m", "base_url" => "https://solo.example.com/v1", "api_key" => "k"}
    ]
    model_config = {"name" => "test-model", "providers" => [{"provider" => "solo", "primary" => true}]}
    s = ProviderSelector.new("test-model", providers, model_config: model_config,
      circuit_failure_threshold: 1, circuit_cooldown: 600)

    s.record_failure("solo")

    ordered = s.ordered_providers
    assert_equal 1, ordered.length, "last-resort must still return the only provider"
    assert_equal "solo", ordered.first["provider"]
  end

  # Last resort: when every provider is circuit-broken (no healthy alternative),
  # ordered_providers returns all providers, active first (rotate order).
  def test_ordered_providers_last_resort_all_circuit_open
    s = ProviderSelector.new("test-model", @providers, model_config: @model_config,
      circuit_failure_threshold: 1, circuit_cooldown: 600)

    s.record_failure("prov_a")
    s.record_failure("prov_b")

    ordered = s.ordered_providers
    assert_equal 2, ordered.length, "last-resort must return both providers when no alternative exists"
    assert_equal "prov_a", ordered.first["provider"], "active provider should come first"
    assert_equal ["prov_a", "prov_b"], ordered.map { |p| p["provider"] }
  end

  # --- rolling_tps tests ---

  def test_rolling_tps_returns_nil_with_no_samples
    assert_nil selector.rolling_tps("prov_a", window: 60)
  end

  def test_rolling_tps_time_weighted_aggregate
    # Total tokens / total decode time: 300 tokens / (1s + 1s) = 150.0
    selector.update_metrics("prov_a", 1.0, 100.0, tokens: 100)
    selector.update_metrics("prov_a", 1.0, 200.0, tokens: 200)
    m = selector.rolling_tps("prov_a", window: 60)
    refute_nil m
    assert_equal 2, m[:n]
    assert_in_delta 150.0, m[:aggregate], 0.1
    assert_equal 300, m[:total_tokens]
  end

  def test_rolling_tps_ignores_zero_tps_sample
    selector.update_metrics("prov_a", 1.0, 0.0, tokens: 10)
    selector.update_metrics("prov_a", 1.0, 50.0, tokens: 100)
    m = selector.rolling_tps("prov_a", window: 60)
    refute_nil m
    assert_in_delta 50.0, m[:aggregate], 0.1
  end

  def test_rolling_tps_aggregate_nil_without_tokens
    # Samples without tokens produce no aggregate and no median/p90
    # (percentiles require samples with >= PERCENTILE_MIN_TOKENS).
    selector.update_metrics("prov_a", 1.0, 100.0)
    selector.update_metrics("prov_a", 1.0, 200.0)
    m = selector.rolling_tps("prov_a", window: 60)
    refute_nil m
    assert_nil m[:aggregate]
    assert_nil m[:median]
    assert_nil m[:p90]
    assert_equal 0, m[:total_tokens]
  end

  def test_rolling_tps_window_filters_old_samples
    selector.update_metrics("prov_a", 1.0, 100.0, tokens: 100)
    # Backdate the sample beyond the eval window
    samples = selector.instance_variable_get(:@samples)["prov_a"]
    samples[0][:timestamp] = Time.now.to_f - 120
    m = selector.rolling_tps("prov_a", window: 60)
    assert_nil m
  end

  def test_rolling_tps_median_and_p90
    # 10 samples at tps 10,20,...,100, each with enough tokens to pass
    # the PERCENTILE_MIN_TOKENS filter for median/p90 computation.
    10.times { |i| selector.update_metrics("prov_a", 1.0, (i + 1) * 10.0, tokens: 100) }
    m = selector.rolling_tps("prov_a", window: 60)
    refute_nil m
    # sorted: [10,20,...,100], p50 = ceil(10*0.5)=5th = 50, p90 = ceil(10*0.9)=9th = 90
    assert_equal 50.0, m[:median]
    assert_equal 90.0, m[:p90]
  end

  def test_tps_active_true_within_window
    selector.update_metrics("prov_a", 1.0, 50.0)
    assert selector.tps_active?("prov_a", window: 10)
  end

  def test_tps_active_false_outside_window
    selector.update_metrics("prov_a", 1.0, 50.0)
    samples = selector.instance_variable_get(:@samples)["prov_a"]
    samples[0][:timestamp] = Time.now.to_f - 20
    refute selector.tps_active?("prov_a", window: 10)
  end

  def test_tps_active_false_with_no_samples
    refute selector.tps_active?("prov_a", window: 10)
  end

  def test_rolling_tps_mixed_samples_some_without_tokens
    # One sample with tokens, one without — aggregate uses only the first
    selector.update_metrics("prov_a", 1.0, 100.0, tokens: 100)
    selector.update_metrics("prov_a", 1.0, 200.0)
    m = selector.rolling_tps("prov_a", window: 60)
    refute_nil m
    assert_equal 100.0, m[:aggregate]
    assert_equal 2, m[:n]
    assert_equal 100, m[:total_tokens]
  end

  def test_rolling_tps_percentile_filter_excludes_short_samples
    # Short request (10 tokens, high TPS) should be excluded from
    # median/p90 but still counted in n and total_tokens.
    selector.update_metrics("prov_a", 1.0, 500.0, tokens: 10)
    selector.update_metrics("prov_a", 1.0, 50.0, tokens: 200)
    selector.update_metrics("prov_a", 1.0, 60.0, tokens: 300)
    m = selector.rolling_tps("prov_a", window: 60)
    refute_nil m
    assert_equal 3, m[:n]
    assert_equal 510, m[:total_tokens]
    # median/p90 only from the 200+ token samples: [50.0, 60.0]
    assert_equal 50.0, m[:median]
    assert_equal 60.0, m[:p90]
    # aggregate uses all token-bearing samples (time-weighted)
    expected_agg = 510.0 / (10.0 / 500.0 + 200.0 / 50.0 + 300.0 / 60.0)
    assert_in_delta expected_agg, m[:aggregate], 0.1
  end

  def test_rolling_tps_all_samples_below_threshold
    # All samples below PERCENTILE_MIN_TOKENS — aggregate still computed
    # (time-weighted), but median/p90 are nil.
    selector.update_metrics("prov_a", 1.0, 500.0, tokens: 10)
    selector.update_metrics("prov_a", 1.0, 300.0, tokens: 20)
    m = selector.rolling_tps("prov_a", window: 60)
    refute_nil m
    assert_equal 2, m[:n]
    assert_nil m[:median]
    assert_nil m[:p90]
    refute_nil m[:aggregate], "aggregate should still be computed from time-weighted throughput"
  end

  def test_ordered_providers_cache_respects_auto_switch_flag
    providers = [
      {"provider" => "prov_a", "model" => "m-a", "base_url" => "https://a.example.com/v1", "api_key" => "ka"},
      {"provider" => "prov_b", "model" => "m-b", "base_url" => "https://b.example.com/v1", "api_key" => "kb"},
      {"provider" => "prov_c", "model" => "m-c", "base_url" => "https://c.example.com/v1", "api_key" => "kc"}
    ]
    model_config = {"name" => "multi", "providers" => [
      {"provider" => "prov_a", "model" => "m-a", "primary" => true},
      {"provider" => "prov_b", "model" => "m-b"},
      {"provider" => "prov_c", "model" => "m-c"}
    ]}
    s = ProviderSelector.new("multi", providers, model_config: model_config)
    3.times { s.update_metrics("prov_b", 5.0, 5.0, tokens: 100) }
    3.times { s.update_metrics("prov_c", 0.1, 90.0, tokens: 100) }

    config_order = s.ordered_providers(auto_switch: false).map { |p| p["provider"] }
    assert_equal %w[prov_a prov_b prov_c], config_order

    score_order = s.ordered_providers(auto_switch: true).map { |p| p["provider"] }
    assert_equal "prov_a", score_order.first, "active provider stays first while healthy"
    assert_equal %w[prov_c prov_b], score_order[1..],
      "auto_switch must rank others by score even when the flag toggles on a warm cache"
  end

  def test_persist_active_provider_preserves_config_file_permissions
    require_relative "../lib/config_store"
    mock_path = File.join(__dir__, "tmp_perm_config_#{Process.pid}.yaml")
    old_method = ProviderSelector.method(:config_path)
    begin
      cfg = MOCK_CONFIG.merge(
        "models" => [{
          "name" => "test-model",
          "providers" => [
            {"provider" => "prov_a", "model" => "model-a", "primary" => true},
            {"provider" => "prov_b", "model" => "model-b"}
          ]
        }]
      )
      File.write(mock_path, YAML.dump(cfg))
      File.chmod(0o600, mock_path)
      ProviderSelector.define_singleton_method(:config_path) { mock_path }

      ProviderSelector.persist_active_provider("test-model", 1, logger: NullLogger.new)

      assert_equal 0o600, File.stat(mock_path).mode & 0o777,
        "rewriting config.yaml must not widen permissions on a file holding API keys"
      raw = YAML.unsafe_load_file(mock_path)
      assert raw["models"].first["providers"][1]["primary"], "active provider must be marked primary"
    ensure
      ProviderSelector.define_singleton_method(:config_path, old_method)
      File.delete(mock_path) if File.exist?(mock_path)
    end
  end

  def test_persist_active_provider_ignores_negative_index
    require_relative "../lib/config_store"
    mock_path = File.join(__dir__, "tmp_oob_config_#{Process.pid}.yaml")
    old_method = ProviderSelector.method(:config_path)
    begin
      cfg = MOCK_CONFIG.merge(
        "models" => [{
          "name" => "test-model",
          "providers" => [
            {"provider" => "prov_a", "model" => "model-a", "primary" => true},
            {"provider" => "prov_b", "model" => "model-b"}
          ]
        }]
      )
      original = YAML.dump(cfg)
      File.write(mock_path, original)
      ProviderSelector.define_singleton_method(:config_path) { mock_path }

      ProviderSelector.persist_active_provider("test-model", -1, logger: NullLogger.new)

      assert_equal original, File.read(mock_path), "negative index must not mark the last provider primary"
    ensure
      ProviderSelector.define_singleton_method(:config_path, old_method)
      File.delete(mock_path) if File.exist?(mock_path)
    end
  end

  def test_persist_active_provider_narrows_preexisting_temp_file_before_write
    require_relative "../lib/config_store"
    mock_path = File.join(__dir__, "tmp_preexist_config_#{Process.pid}.yaml")
    tmp_path = "#{mock_path}.tmp.#{Process.pid}"
    old_method = ProviderSelector.method(:config_path)
    observed_mode = nil
    logs = []
    logger = Class.new(NullLogger) do
      define_method(:warn) { |m| logs << m }
    end.new
    begin
      cfg = MOCK_CONFIG.merge(
        "models" => [{
          "name" => "test-model",
          "providers" => [
            {"provider" => "prov_a", "model" => "model-a", "primary" => true},
            {"provider" => "prov_b", "model" => "model-b"}
          ]
        }]
      )
      File.write(mock_path, YAML.dump(cfg))
      File.chmod(0o600, mock_path)
      File.write(tmp_path, "stale")
      File.chmod(0o644, tmp_path)
      ProviderSelector.define_singleton_method(:config_path) { mock_path }
      orig_open = File.method(:open)
      File.define_singleton_method(:open) do |path, *args, **kw, &blk|
        if path == tmp_path && blk
          wrapped = proc do |file|
            file.define_singleton_method(:write) do |data|
              observed_mode ||= File.stat(path).mode & 0o777
              super(data)
            end
            blk.call(file)
          end
          orig_open.call(path, *args, **kw, &wrapped)
        else
          orig_open.call(path, *args, **kw, &blk)
        end
      end

      ProviderSelector.persist_active_provider("test-model", 1, logger: logger)

      assert_equal 0o600, observed_mode, "temp file must be narrowed before secrets are written (logs: #{logs.inspect})"
      assert_equal 0o600, File.stat(mock_path).mode & 0o777
      refute File.exist?(tmp_path)
    ensure
      File.define_singleton_method(:open, orig_open) if orig_open
      ProviderSelector.define_singleton_method(:config_path, old_method)
      File.delete(mock_path) if File.exist?(mock_path)
      File.delete(tmp_path) if File.exist?(tmp_path)
    end
  end

  def test_persist_active_provider_falls_back_to_0600_when_stat_fails
    require_relative "../lib/config_store"
    mock_path = File.join(__dir__, "tmp_stat_fail_config_#{Process.pid}.yaml")
    old_method = ProviderSelector.method(:config_path)
    orig_stat = File.method(:stat)
    begin
      cfg = MOCK_CONFIG.merge(
        "models" => [{
          "name" => "test-model",
          "providers" => [
            {"provider" => "prov_a", "model" => "model-a", "primary" => true},
            {"provider" => "prov_b", "model" => "model-b"}
          ]
        }]
      )
      File.write(mock_path, YAML.dump(cfg))
      File.chmod(0o644, mock_path)
      ProviderSelector.define_singleton_method(:config_path) { mock_path }
      File.define_singleton_method(:stat) do |path|
        raise Errno::ENOENT, path if path == mock_path
        orig_stat.call(path)
      end

      ProviderSelector.persist_active_provider("test-model", 1, logger: NullLogger.new)
    ensure
      File.define_singleton_method(:stat, orig_stat)
      ProviderSelector.define_singleton_method(:config_path, old_method)
    end

    assert_equal 0o600, File.stat(mock_path).mode & 0o777, "stat failure must fall back to 0600, not the umask"
  ensure
    File.delete(mock_path) if mock_path && File.exist?(mock_path)
  end

  def test_persist_active_provider_removes_temp_file_when_rename_fails
    require_relative "../lib/config_store"
    mock_path = File.join(__dir__, "tmp_rename_fail_config_#{Process.pid}.yaml")
    old_method = ProviderSelector.method(:config_path)
    old_rename = File.method(:rename)
    begin
      cfg = MOCK_CONFIG.merge(
        "models" => [{
          "name" => "test-model",
          "providers" => [
            {"provider" => "prov_a", "model" => "model-a", "primary" => true},
            {"provider" => "prov_b", "model" => "model-b"}
          ]
        }]
      )
      original = YAML.dump(cfg)
      File.write(mock_path, original)
      ProviderSelector.define_singleton_method(:config_path) { mock_path }
      File.define_singleton_method(:rename) { |*_args| raise Errno::EIO, "disk error" }

      ProviderSelector.persist_active_provider("test-model", 1, logger: NullLogger.new)

      assert_empty Dir.glob("#{mock_path}.tmp.*"), "failed rename must not leave a credentials copy behind"
      assert_equal original, File.read(mock_path)
    ensure
      File.define_singleton_method(:rename, old_rename)
      ProviderSelector.define_singleton_method(:config_path, old_method)
      File.delete(mock_path) if File.exist?(mock_path)
    end
  end

  def test_ordered_providers_returns_provider_after_circuit_cooldown
    providers = [
      {"provider" => "prov_a", "model" => "m-a", "base_url" => "https://a.example.com/v1", "api_key" => "ka"},
      {"provider" => "prov_b", "model" => "m-b", "base_url" => "https://b.example.com/v1", "api_key" => "kb"}
    ]
    model_config = {"name" => "multi", "providers" => [
      {"provider" => "prov_a", "model" => "m-a", "primary" => true},
      {"provider" => "prov_b", "model" => "m-b"}
    ]}
    s = ProviderSelector.new("multi", providers, model_config: model_config,
      circuit_failure_threshold: 2, circuit_cooldown: 0.05)
    non_active = s.providers[1]
    2.times { s.record_failure(non_active) }
    refute_includes s.ordered_providers(auto_switch: false).map { |p| p["provider"] }, "prov_b"
    sleep 0.1
    assert_includes s.ordered_providers(auto_switch: false).map { |p| p["provider"] }, "prov_b",
      "provider must return once its circuit cooldown expires"
  end

  def test_restore_state_uses_active_key_for_duplicate_provider_names
    providers = [
      {"provider" => "p_a", "model" => "small", "base_url" => "https://a.example.com/v1", "api_key" => "k"},
      {"provider" => "p_a", "model" => "large", "base_url" => "https://a.example.com/v1", "api_key" => "k"}
    ]
    model_config = {"name" => "dup", "providers" => [
      {"provider" => "p_a", "model" => "small", "primary" => true},
      {"provider" => "p_a", "model" => "large"}
    ]}
    sel = ProviderSelector.new("dup", providers, model_config: model_config)
    sel.instance_variable_set(:@active_index, 1)
    state = JSON.parse(JSON.generate(sel.to_state))
    fresh = ProviderSelector.new("dup", providers, model_config: model_config)

    fresh.restore_state!(state)

    assert_equal "large", fresh.ordered_providers(auto_switch: false).first["model"]
  end

  def test_restore_state_without_active_key_uses_config_primary_duplicate
    providers = [
      {"provider" => "p_a", "model" => "small", "base_url" => "https://a.example.com/v1", "api_key" => "k"},
      {"provider" => "p_a", "model" => "large", "base_url" => "https://a.example.com/v1", "api_key" => "k"}
    ]
    model_config = {"name" => "dup", "providers" => [
      {"provider" => "p_a", "model" => "small"},
      {"provider" => "p_a", "model" => "large", "primary" => true}
    ]}
    sel = ProviderSelector.new("dup", providers, model_config: model_config)
    state = JSON.parse(JSON.generate(sel.to_state))
    state.delete("active_key")
    fresh = ProviderSelector.new("dup", providers, model_config: model_config)

    fresh.restore_state!(state)

    assert_equal "large", fresh.ordered_providers(auto_switch: false).first["model"]
  end
end
