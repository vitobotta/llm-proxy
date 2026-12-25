# frozen_string_literal: true

require_relative "test_helper"

class TestRetryLogic < Minitest::Test
  class MockApp
    include HTTPSupport

    attr_reader :slept

    def initialize(max_attempts: 3, backoff_base: 1)
      @max_attempts = max_attempts
      @backoff_base = backoff_base
      @slept = []
    end

    def settings
      Struct.new(:max_attempts, :backoff_base, :logger).new(@max_attempts, @backoff_base, NullLogger.new)
    end

    def sleep(duration)
      @slept << duration
    end
  end

  def test_successful_first_attempt
    app = MockApp.new
    result = app.try_with_retries(log_prefix: "[test]", body_model: "m") do
      {success: true}
    end

    assert result[:success]
  end

  def test_retries_on_retryable_error_then_succeeds
    app = MockApp.new(max_attempts: 3)
    call_count = 0
    result = app.try_with_retries(log_prefix: "[test]", body_model: "m") do
      call_count += 1
      if call_count < 2
        raise HTTPSupport::RetryableError, "temporary failure"
      end
      {success: true}
    end

    assert result[:success]
    assert_equal 2, call_count
  end

  def test_returns_failure_after_max_attempts
    app = MockApp.new(max_attempts: 2)
    result = app.try_with_retries(log_prefix: "[test]", body_model: "m") do
      raise HTTPSupport::RetryableError, "persistent failure"
    end

    refute result[:success]
    assert_match(/Failed after 2 attempts/, result[:error])
    assert_match(/persistent failure/, result[:detail])
  end

  def test_client_disconnected_returns_immediately
    app = MockApp.new
    result = app.try_with_retries(log_prefix: "[test]", body_model: "m") do
      raise HTTPSupport::ClientDisconnected
    end

    refute result[:success]
    assert_equal "Client disconnected", result[:error]
  end

  def test_eof_retries_dont_count_against_attempts
    app = MockApp.new(max_attempts: 2)
    eof_count = 0
    result = app.try_with_retries(log_prefix: "[test]", body_model: "m") do
      eof_count += 1
      if eof_count <= 1
        raise EOFError
      end
      {success: true}
    end

    assert result[:success]
  end

  def test_eof_persistent_counts_as_attempt
    app = MockApp.new(max_attempts: 2)
    result = app.try_with_retries(log_prefix: "[test]", body_model: "m") do
      raise EOFError
    end

    refute result[:success]
  end

  def test_timeout_retries
    app = MockApp.new(max_attempts: 2)
    result = app.try_with_retries(log_prefix: "[test]", body_model: "m") do
      raise Net::ReadTimeout
    end

    refute result[:success]
  end

  def test_backoff_includes_jitter
    app = MockApp.new(backoff_base: 2)
    durations = []
    20.times do
      app = MockApp.new(backoff_base: 2)
      app.backoff(0)
      durations << app.slept.first
    end

    unique = durations.uniq
    assert unique.length > 1, "Backoff durations should vary due to jitter"
  end

  def test_generic_error_retries
    app = MockApp.new(max_attempts: 2)
    result = app.try_with_retries(log_prefix: "[test]", body_model: "m") do
      raise StandardError, "something broke"
    end

    refute result[:success]
    assert_match(/something broke/, result[:detail])
  end

  def test_maybe_retry_honors_retry_after_within_deadline
    app = MockApp.new(max_attempts: 3)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 100
    assert app.maybe_retry(1, retry_after: 5, deadline: deadline)
    assert_equal [5.0], app.slept
  end

  def test_maybe_retry_skips_retry_when_retry_after_exceeds_deadline
    app = MockApp.new(max_attempts: 3)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    refute app.maybe_retry(1, retry_after: 3600, deadline: deadline)
    assert_empty app.slept, "must not sleep past the request deadline"
  end

  def test_maybe_retry_skips_backoff_when_deadline_already_passed
    app = MockApp.new(max_attempts: 3)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 1
    refute app.maybe_retry(1, deadline: deadline)
    assert_empty app.slept
  end

  def test_try_with_retries_stops_when_retry_after_would_exceed_deadline
    app = MockApp.new(max_attempts: 3)
    error = HTTPSupport::RetryableError.new("rate limited", retry_after: 3600)
    result = app.try_with_retries(log_prefix: "[test]", body_model: "m", deadline_remaining: 5) do
      raise error
    end

    refute result[:success]
    assert_empty app.slept, "request deadline must bound Retry-After sleeps"
  end

  def test_timeout_retry_skipped_by_deadline_logs_prefix_and_reports_one_attempt
    captured = []
    logger = Object.new
    logger.define_singleton_method(:info) { |m| }
    logger.define_singleton_method(:warn) { |m| captured << m }
    logger.define_singleton_method(:error) { |m| captured << m }
    logger.define_singleton_method(:debug) { |m| }
    app = MockApp.new(max_attempts: 3, backoff_base: 60)
    app.define_singleton_method(:settings) do
      Struct.new(:max_attempts, :backoff_base, :logger).new(3, 60, logger)
    end
    result = app.try_with_retries(log_prefix: "[t]", body_model: "m", deadline_remaining: 1) do
      raise Net::ReadTimeout
    end

    refute result[:success]
    assert_match(/Timeout after 1 attempt\b/, result[:error])
    assert(captured.any? { |m| m.start_with?("[t] Skipping retry:") && m.include?("remaining deadline") },
      captured.inspect)
    assert_empty app.slept
  end

  def test_retry_after_beyond_deadline_returns_provider_pause
    app = MockApp.new(max_attempts: 3)
    error = HTTPSupport::RetryableError.new("rate limited", retry_after: 3600)
    result = app.try_with_retries(log_prefix: "[t]", body_model: "m", deadline_remaining: 5) do
      raise error
    end

    refute result[:success]
    assert_equal "retry_after", result[:quota_pause_reason]
    assert_in_delta Time.now.to_f + 3600, result[:quota_pause_until], 10
    assert_match(/Rate limited: retry after 3600s/, result[:error])
    assert_empty app.slept, "must not sleep past the request deadline"
  end

  def test_retry_after_beyond_deadline_pauses_on_last_attempt
    app = MockApp.new(max_attempts: 1)
    error = HTTPSupport::RetryableError.new("x", retry_after: 3600)
    result = app.try_with_retries(log_prefix: "[t]", body_model: "m", deadline_remaining: 5) do
      raise error
    end

    refute result[:success]
    assert_equal "retry_after", result[:quota_pause_reason]
    assert_in_delta Time.now.to_f + 3600, result[:quota_pause_until], 10
    assert_empty app.slept
  end

  def test_retry_after_pause_is_capped_to_max_retry_after
    app = MockApp.new(max_attempts: 3)
    error = HTTPSupport::RetryableError.new("x", retry_after: 10**9)
    result = app.try_with_retries(log_prefix: "[t]", body_model: "m", deadline_remaining: 5) do
      raise error
    end

    refute result[:success]
    assert_equal "retry_after", result[:quota_pause_reason]
    assert_in_delta Time.now.to_f + HTTPSupport::MAX_RETRY_AFTER, result[:quota_pause_until], 10
  end

  def test_retryable_error_without_retry_after_reports_one_attempt
    app = MockApp.new(max_attempts: 3, backoff_base: 1)
    result = app.try_with_retries(log_prefix: "[t]", body_model: "m", deadline_remaining: 0.001) do
      raise HTTPSupport::RetryableError.new("x")
    end

    refute result[:success]
    assert_match(/Failed after 1 attempt\b/, result[:error])
    assert_empty app.slept
  end

  def test_ttft_timeout_branch_respects_deadline
    app = MockApp.new(max_attempts: 3, backoff_base: 1)
    calls = 0
    result = app.try_with_retries(log_prefix: "[t]", body_model: "m", deadline_remaining: 0.001) do
      calls += 1
      raise HTTPSupport::TTFTTimeoutError, "no first token"
    end

    assert_equal 1, calls
    assert_empty app.slept
    assert_match(/TTFT timeout after 1 attempt/, result[:error])
  end

  def test_timeout_branch_respects_deadline
    app = MockApp.new(max_attempts: 3, backoff_base: 1)
    calls = 0
    result = app.try_with_retries(log_prefix: "[t]", body_model: "m", deadline_remaining: 0.001) do
      calls += 1
      raise Net::ReadTimeout
    end

    assert_equal 1, calls
    assert_empty app.slept
    assert_match(/Timeout after 1 attempt/, result[:error])
  end

  def test_generic_error_branch_respects_deadline
    app = MockApp.new(max_attempts: 3, backoff_base: 1)
    calls = 0
    result = app.try_with_retries(log_prefix: "[t]", body_model: "m", deadline_remaining: 0.001) do
      calls += 1
      raise "boom"
    end

    assert_equal 1, calls
    assert_empty app.slept
    assert_match(/Error after 1 attempt/, result[:error])
  end

  def test_eof_branch_respects_deadline_after_two_free_retries
    app = MockApp.new(max_attempts: 3, backoff_base: 1)
    calls = 0
    result = app.try_with_retries(log_prefix: "[t]", body_model: "m", deadline_remaining: 0.001) do
      calls += 1
      raise EOFError
    end

    assert_equal 3, calls, "two EOF retries do not count against attempts"
    assert_empty app.slept
    assert_match(/Connection reset after 1 attempt/, result[:error])
  end
end
