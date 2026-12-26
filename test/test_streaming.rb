# frozen_string_literal: true

require_relative "test_helper"

class TestStreaming < Minitest::Test
  include Streaming

  def test_parse_chunk_detects_thinking
    chunk = 'data: {"choices":[{"delta":{"reasoning_content":"hello"}}]}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.has_thinking
    refute cr.has_content
  end

  def test_parse_chunk_detects_content
    chunk = 'data: {"choices":[{"delta":{"content":"world"}}]}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.has_content
    refute cr.has_thinking
  end

  def test_parse_chunk_detects_tool_calls
    chunk = 'data: {"choices":[{"delta":{"tool_calls":[{"id":"x","function":{"name":"f"}}]}}]}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.has_tool_call
    assert cr.has_content
  end

  def test_parse_chunk_extracts_usage
    chunk = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":50}}\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert_equal({"prompt_tokens" => 10, "completion_tokens" => 50}, cr.usage)
  end

  def test_parse_chunk_word_usage_in_content_is_not_treated_as_usage_block
    # The fast-path `chunk.include?("usage")` will fire, but the actual
    # JSON has no `usage` key — so parse_chunk should return usage=nil.
    chunk = 'data: {"choices":[{"delta":{"content":"Check your usage limit"}}]}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert_nil cr.usage
    assert cr.has_content
  end

  def test_parse_chunk_word_content_inside_string_does_not_set_has_content
    # The substring "content" appears inside a string value, not as a JSON key.
    # The regex requires it to be preceded by a non-identifier char and followed
    # by `:`, so it must not match here.
    chunk = 'data: {"choices":[{"delta":{"role":"assistant","name":"my_content_helper"}}]}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    refute cr.has_content, "content substring inside a value must not flip has_content"
  end

  def test_parse_chunk_handles_chunk_with_only_done
    cr = Streaming.parse_chunk("data: [DONE]\n\n")
    refute cr.has_content
    refute cr.has_thinking
    assert_nil cr.usage
  end

  def test_parse_chunk_oversize_chunk_does_not_blow_up
    # A 1 MB chunk built from many tiny SSE lines — parse_chunk must complete.
    chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"x\"}}]}\n\n" * 10_000
    cr = Streaming.parse_chunk(chunk)
    assert cr.has_content
  end

  def test_parse_chunk_ignores_done_line
    chunk = "data: [DONE]\n\n"
    cr = Streaming.parse_chunk(chunk)
    refute cr.has_thinking
    refute cr.has_content
    refute cr.has_tool_call
    assert_nil cr.usage
  end

  def test_parse_chunk_skips_invalid_json_in_usage_scan
    chunk = "data: {not json}\ndata: {\"choices\":[],\"usage\":{\"completion_tokens\":5}}\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert_equal({"completion_tokens" => 5}, cr.usage)
  end

  def test_extract_token_counts_openai_format
    usage = {"completion_tokens" => 100, "completion_tokens_details" => {"reasoning_tokens" => 30}}
    result = Streaming.extract_token_counts(usage)
    assert_equal 100, result[:completion]
    assert_equal 30, result[:thinking]
    assert_equal 70, result[:content]
  end

  def test_extract_token_counts_anthropic_format
    usage = {"output_tokens" => 80, "output_tokens_details" => {"reasoning_tokens" => 20}}
    result = Streaming.extract_token_counts(usage)
    assert_equal 80, result[:completion]
    assert_equal 20, result[:thinking]
    assert_equal 60, result[:content]
  end

  def test_extract_token_counts_no_thinking
    usage = {"completion_tokens" => 50}
    result = Streaming.extract_token_counts(usage)
    assert_equal 50, result[:completion]
    assert_equal 0, result[:thinking]
    assert_equal 50, result[:content]
    refute result[:content_clamped]
  end

  def test_extract_token_counts_clamps_negative_content
    usage = {"completion_tokens" => 10, "completion_tokens_details" => {"reasoning_tokens" => 30}}
    result = Streaming.extract_token_counts(usage)
    assert_equal 10, result[:completion]
    assert_equal 30, result[:thinking]
    assert_equal 0, result[:content], "content must be clamped to 0 instead of going negative"
    assert result[:content_clamped]
  end

  def test_note_negative_content_once_returns_true_only_first_time
    Streaming.reset_negative_token_warnings!
    assert_equal true, Streaming.note_negative_content_once("k1")
    assert_equal false, Streaming.note_negative_content_once("k1")
    assert_equal true, Streaming.note_negative_content_once("k2")
  end

  def test_compute_tps_normal
    # 100 tokens from first to last span 99 inter-token intervals.
    result = Streaming.compute_tps(100, 0.0, 1.0)
    assert_equal 99.0, result
  end

  def test_compute_tps_single_token_has_no_decode_interval
    assert_nil Streaming.compute_tps(1, 0.0, 1.0)
  end

  def test_compute_tps_short_window_is_rejected
    assert_nil Streaming.compute_tps(100, 0.0, 0.05), "windows below MIN_TPS_DURATION are timing noise"
    assert_equal 990.0, Streaming.compute_tps(100, 0.0, Streaming::MIN_TPS_DURATION)
  end

  def test_compute_tps_zero_elapsed
    result = Streaming.compute_tps(100, 0.0, 0.0)
    assert_nil result
  end

  def test_compute_tps_zero_tokens
    result = Streaming.compute_tps(0, 0.0, 1.0)
    assert_nil result
  end

  def test_compute_tps_nil_inputs
    assert_nil Streaming.compute_tps(nil, 0.0, 1.0)
    assert_nil Streaming.compute_tps(100, nil, 1.0)
    assert_nil Streaming.compute_tps(100, 0.0, nil)
  end

  def test_timer_tracker_records_thinking_timers
    timers = Streaming::TimerTracker.new
    now = 100.0
    timers.record_thinking(now)

    assert_equal now, timers.first_thinking
    assert_equal now, timers.last_thinking
    assert_equal now, timers.first_token
    assert timers.thinking_detected
  end

  def test_timer_tracker_records_content_timers
    timers = Streaming::TimerTracker.new
    now = 100.0
    timers.record_content(now)

    assert_equal now, timers.first_content
    assert_equal now, timers.last_content
    assert_equal now, timers.first_token
    assert timers.content_detected
  end

  def test_timer_tracker_first_token_unchanged_on_subsequent_chunks
    timers = Streaming::TimerTracker.new
    timers.record_thinking(100.0)
    timers.record_content(200.0)

    assert_equal 100.0, timers.first_token
    assert_equal 200.0, timers.last_content
  end

  def test_parse_chunk_ignores_empty_content_in_role_delta
    chunk = 'data: {"choices":[{"delta":{"role":"assistant","content":""}}]}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    refute cr.has_content, "empty content in role delta should not trigger content detection"
  end

  def test_parse_chunk_does_not_confuse_reasoning_content_as_content
    chunk = 'data: {"choices":[{"delta":{"reasoning_content":"thinking..."}}]}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.has_thinking, "should detect thinking"
    refute cr.has_content, "reasoning_content should not trigger content detection"
  end

  # --- consume_stream ---

  def test_consume_stream_extracts_usage_from_final_chunk
    usage_chunk = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15}}\n\n"
    done_chunk = "data: [DONE]\n\n"
    response = MockResponse.new([usage_chunk, done_chunk])
    tracker = Streaming::TimerTracker.new

    usage, _perf_metrics, _server_duration = Streaming.consume_stream(response, tracker: tracker)
    assert_equal({"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}, usage)
  end

  def test_consume_stream_returns_nil_when_no_usage
    content_chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n"
    done_chunk = "data: [DONE]\n\n"
    response = MockResponse.new([content_chunk, done_chunk])
    tracker = Streaming::TimerTracker.new

    usage, _perf_metrics, _server_duration = Streaming.consume_stream(response, tracker: tracker)
    assert_nil usage
  end

  def test_consume_stream_tracks_thinking_timestamps
    think_chunk = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"hmm\"}}]}\n\n"
    done_chunk = "data: [DONE]\n\n"
    response = MockResponse.new([think_chunk, done_chunk])
    tracker = Streaming::TimerTracker.new

    Streaming.consume_stream(response, tracker: tracker)
    assert tracker.thinking_detected
    assert tracker.first_thinking
    assert tracker.last_thinking
  end

  def test_consume_stream_tracks_content_timestamps
    content_chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"hello\"}}]}\n\n"
    done_chunk = "data: [DONE]\n\n"
    response = MockResponse.new([content_chunk, done_chunk])
    tracker = Streaming::TimerTracker.new

    Streaming.consume_stream(response, tracker: tracker)
    assert tracker.content_detected
    assert tracker.first_content
    assert tracker.last_content
  end

  def test_consume_stream_yields_chunk_cr_and_now_to_block
    content_chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"yo\"}}]}\n\n"
    response = MockResponse.new([content_chunk])
    tracker = Streaming::TimerTracker.new
    yielded = []

    Streaming.consume_stream(response, tracker: tracker) do |chunk, cr, now|
      yielded << {chunk: chunk, cr: cr, now: now}
    end

    assert_equal 1, yielded.length
    assert_equal content_chunk, yielded[0][:chunk]
    assert yielded[0][:cr].is_a?(Streaming::ChunkResult)
    assert yielded[0][:now].is_a?(Numeric)
  end

  def test_consume_stream_calls_block_for_every_chunk
    chunks = [
      "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"a\"}}]}\n\n",
      "data: {\"choices\":[{\"delta\":{\"content\":\"b\"}}]}\n\n",
      "data: [DONE]\n\n"
    ]
    response = MockResponse.new(chunks)
    tracker = Streaming::TimerTracker.new
    call_count = 0

    Streaming.consume_stream(response, tracker: tracker) { |_c, _cr, _n| call_count += 1 }
    assert_equal 3, call_count
  end

  def test_consume_stream_last_usage_wins
    usage1 = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2}}\n\n"
    usage2 = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5}}\n\n"
    response = MockResponse.new([usage1, usage2])
    tracker = Streaming::TimerTracker.new

    usage, _perf_metrics, _server_duration = Streaming.consume_stream(response, tracker: tracker)
    assert_equal({"prompt_tokens" => 10, "completion_tokens" => 5}, usage)
  end

  # --- stream_response ---

  def test_stream_response_success_with_usage
    usage_json = {choices: [], usage: {prompt_tokens: 10, completion_tokens: 5}}.to_json
    content_json = {choices: [{delta: {content: "hi"}}]}.to_json
    chunks = "data: #{content_json}\n\ndata: #{usage_json}\n\ndata: [DONE]\n\n"
    response = MockHTTPResponse.new("200", chunks)
    http = MockHTTP.new(response)
    request = Object.new

    result = Streaming.stream_response(http, request, 1000.0)

    assert_nil result[:error]
    assert_equal 1000.0, result[:request_start]
    assert result[:usage_data].is_a?(Hash)
    assert_equal 10, result[:usage_data]["prompt_tokens"]
    assert result[:first_token_time], "first_token_time should be set after content chunk"
    assert result[:first_content_time], "first_content_time should be set"
  end

  def test_stream_response_error_returns_error_hash
    response = MockHTTPResponse.new("500", "Internal Server Error")
    http = MockHTTP.new(response)
    request = Object.new

    result = Streaming.stream_response(http, request, 1000.0)

    assert result[:error], "should return error for non-200"
    assert_includes result[:error], "500"
    assert_includes result[:error], "Internal Server Error"
  end

  def test_stream_response_success_without_usage
    content_json = {choices: [{delta: {content: "hello"}}]}.to_json
    chunks = "data: #{content_json}\n\ndata: [DONE]\n\n"
    response = MockHTTPResponse.new("200", chunks)
    http = MockHTTP.new(response)
    request = Object.new

    result = Streaming.stream_response(http, request, 1000.0)

    assert_nil result[:error]
    assert_nil result[:usage_data]
    assert result[:first_token_time]
    assert result[:first_content_time]
  end

  def test_stream_response_calls_on_chunk_callback
    content_json = {choices: [{delta: {content: "x"}}]}.to_json
    chunks = "data: #{content_json}\n\ndata: [DONE]\n\n"
    response = MockHTTPResponse.new("200", chunks)
    http = MockHTTP.new(response)
    request = Object.new
    received = []

    Streaming.stream_response(http, request, 1000.0, on_chunk: ->(chunk, cr, now) {
      received << {chunk: chunk, has_content: cr.has_content, now: now}
    })

    assert received.length >= 1, "on_chunk should have been called"
    assert received.any? { |r| r[:has_content] }, "at least one chunk should have content"
  end

  def test_stream_response_thinking_tracks_thinking_timers
    think_json = {choices: [{delta: {reasoning_content: "thinking..."}}]}.to_json
    content_json = {choices: [{delta: {content: "answer"}}]}.to_json
    chunks = "data: #{think_json}\n\ndata: #{content_json}\n\ndata: [DONE]\n\n"
    response = MockHTTPResponse.new("200", chunks)
    http = MockHTTP.new(response)
    request = Object.new

    result = Streaming.stream_response(http, request, 1000.0)

    assert_nil result[:error]
    assert result[:first_thinking_time], "first_thinking_time should be set"
    assert result[:last_thinking_time], "last_thinking_time should be set"
    assert result[:first_content_time], "first_content_time should be set after content chunk"
  end

  # --- build_stream_result ---

  def test_build_stream_result_with_usage_data
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_thinking(1000.1)
    tracker.record_content(1000.2)
    tracker.record_content(1000.5)

    usage = {"completion_tokens" => 100, "completion_tokens_details" => {"reasoning_tokens" => 30}}
    result = handler.build_stream_result("[test]", tracker, usage)

    assert_equal true, result[:success]
    assert_equal 70, result[:content_tokens]
    assert_equal 30, result[:thinking_tokens]
    assert_in_delta(0.1, result[:ttft], 0.01)
    assert result[:content_tps], "content_tps should be computed"
    assert result[:total_tps], "total_tps should be computed"
  end

  def test_build_stream_result_without_usage_data
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1000.3)

    result = handler.build_stream_result("[test]", tracker, nil)

    assert_equal true, result[:success]
    assert_nil result[:content_tokens]
    assert_nil result[:thinking_tokens]
    assert_nil result[:content_tps]
    assert_nil result[:thinking_tps]
    assert_in_delta(0.3, result[:ttft], 0.01)
  end

  def test_build_stream_result_no_tokens_received
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new

    result = handler.build_stream_result("[test]", tracker, nil)

    assert_equal true, result[:success]
    assert_nil result[:ttft], "ttft should be nil when no tokens received"
  end

  def test_build_stream_result_negative_content_clamped
    Streaming.reset_negative_token_warnings!
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1000.1)
    tracker.record_content(1000.2)

    usage = {"completion_tokens" => 10, "completion_tokens_details" => {"reasoning_tokens" => 30}}
    result = handler.build_stream_result("[test-negative]", tracker, usage)

    assert_equal 0, result[:content_tokens]
    assert_equal 30, result[:thinking_tokens]
  end

  # --- server-side timing (Groq / Fireworks) ---

  def test_extract_token_counts_groq_server_tps
    usage = {"completion_tokens" => 100, "completion_time" => 2.0}
    result = Streaming.extract_token_counts(usage)
    assert_equal 50.0, result[:server_tps]
    assert_equal 100, result[:completion]
    assert_equal 0, result[:thinking]
    assert_equal 100, result[:content]
  end

  def test_extract_token_counts_fireworks_server_tps
    usage = {"completion_tokens" => 100}
    perf_metrics = {"generation-duration" => 2.5}
    result = Streaming.extract_token_counts(usage, perf_metrics: perf_metrics)
    assert_equal 40.0, result[:server_tps]
  end

  def test_extract_token_counts_no_server_tps
    usage = {"completion_tokens" => 50}
    result = Streaming.extract_token_counts(usage)
    assert_nil result[:server_tps]
  end

  def test_build_stream_result_prefers_server_tps
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1000.1)
    tracker.record_content(1000.5)

    usage = {"completion_tokens" => 100, "completion_time" => 2.0}
    result = handler.build_stream_result("[test]", tracker, usage)

    assert_equal 50.0, result[:total_tps], "total_tps should use server-side completion_time"
  end

  def test_extract_token_counts_groq_server_ttft
    usage = {"prompt_time" => 0.2, "queue_time" => 0.05, "completion_tokens" => 100}
    result = Streaming.extract_token_counts(usage)
    assert_equal 0.25, result[:server_ttft]
  end

  def test_extract_token_counts_fireworks_server_ttft
    perf_metrics = {"server-time-to-first-token" => 0.3}
    usage = {"completion_tokens" => 50}
    result = Streaming.extract_token_counts(usage, perf_metrics: perf_metrics)
    assert_equal 0.3, result[:server_ttft]
  end

  def test_build_stream_result_prefers_server_ttft
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1000.5)  # arrival TTFT would be 0.5

    usage = {"prompt_time" => 0.2, "queue_time" => 0.05, "completion_tokens" => 10}
    result = handler.build_stream_result("[test]", tracker, usage)

    assert_in_delta 0.25, result[:ttft], 0.001, "ttft should use server-side prompt_time+queue_time"
  end

  def test_build_stream_result_short_generation_nil_tps
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_thinking(1000.1)
    tracker.record_content(1000.2)
    tracker.record_content(1000.25)

    usage = {"completion_tokens" => 10, "completion_tokens_details" => {"reasoning_tokens" => 3}}
    result = handler.build_stream_result("[test]", tracker, usage)

    assert_nil result[:total_tps], "total_tps should be nil for short generations without server-side timing"
    assert_nil result[:content_tps], "content_tps should be nil for a short arrival window"
  end

  def test_build_stream_result_short_generation_with_server_tps
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1000.1)
    tracker.record_content(1000.2)

    usage = {"completion_tokens" => 10, "completion_time" => 0.5}
    result = handler.build_stream_result("[test]", tracker, usage)

    assert_equal 20.0, result[:total_tps], "server-side TPS should be used even for short generations"
  end

  def test_build_stream_result_long_generation_arrival_tps
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1000.1)
    tracker.record_content(1000.5)

    usage = {"completion_tokens" => 60}
    result = handler.build_stream_result("[test]", tracker, usage)

    assert result[:total_tps], "total_tps should be computed for long generations via arrival window"
    assert_equal 147.5, result[:total_tps]  # (60 - 1) / 0.4s
  end

  def test_parse_chunk_extracts_perf_metrics
    chunk = "data: {\"choices\":[],\"perf_metrics\":{\"generation-duration\":1.5,\"server-time-to-first-token\":0.1}}\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.perf_metrics
    assert_equal 1.5, cr.perf_metrics["generation-duration"]
    assert_equal 0.1, cr.perf_metrics["server-time-to-first-token"]
  end

  def test_consume_stream_extracts_perf_metrics
    perf_chunk = "data: {\"choices\":[],\"perf_metrics\":{\"generation-duration\":1.5}}\n\n"
    done_chunk = "data: [DONE]\n\n"
    response = MockResponse.new([perf_chunk, done_chunk])
    tracker = Streaming::TimerTracker.new

    _usage, perf_metrics, _server_duration = Streaming.consume_stream(response, tracker: tracker)
    assert perf_metrics
    assert_equal 1.5, perf_metrics["generation-duration"]
  end

  def test_parse_chunk_extracts_server_duration_from_energy_comment
    chunk = ": energy {\"energy_joules\": 8.41, \"duration_seconds\": 2.292, \"carbon_g_co2eq\": 0.0001}\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert_equal 2.292, cr.server_duration
  end

  def test_extract_token_counts_tokens_per_second
    usage = {"completion_tokens" => 100, "tokens_per_second" => 51.36}
    result = Streaming.extract_token_counts(usage)
    assert_equal 51.4, result[:server_tps], "server_tps should use tokens_per_second from usage"
  end

  def test_extract_token_counts_server_duration_fallback
    usage = {"completion_tokens" => 100}
    result = Streaming.extract_token_counts(usage, server_duration: 2.5, ttft: 0.5)
    assert_equal 49.5, result[:server_tps], "99 decode intervals / (2.5 - 0.5)s decode window"
    assert_equal :energy, result[:server_tps_source]
  end

  def test_extract_token_counts_server_duration_requires_ttft
    usage = {"completion_tokens" => 100}
    result = Streaming.extract_token_counts(usage, server_duration: 2.5)
    assert_nil result[:server_tps], "total duration is not decode time without a TTFT to subtract"
  end

  def test_extract_token_counts_server_duration_rejects_short_decode_window
    usage = {"completion_tokens" => 100}
    result = Streaming.extract_token_counts(usage, server_duration: 0.302, ttft: 0.3)
    assert_nil result[:server_tps], "0.002s decode window must not produce a huge TPS"
  end

  def test_consume_stream_extracts_server_duration
    usage_chunk = "data: {\"choices\":[],\"usage\":{\"completion_tokens\":50}}\n\n"
    energy_chunk = ": energy {\"duration_seconds\": 1.5}\n\n"
    response = MockResponse.new([usage_chunk, energy_chunk])
    tracker = Streaming::TimerTracker.new

    _usage, _perf_metrics, server_duration = Streaming.consume_stream(response, tracker: tracker)
    assert_equal 1.5, server_duration
  end

  # --- consume_stream TTFT timeout ---

  def test_consume_stream_raises_ttft_timeout_when_no_first_token
    ping_chunk = ": ping\n\n"
    done_chunk = "data: [DONE]\n\n"
    response = MockResponse.new([ping_chunk, done_chunk])
    tracker = Streaming::TimerTracker.new
    request_start = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 100

    assert_raises(HTTPSupport::TTFTTimeoutError) do
      Streaming.consume_stream(response, tracker: tracker, ttft_timeout: 5, request_start: request_start)
    end
  end

  def test_consume_stream_does_not_raise_when_first_token_within_deadline
    content_chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n"
    done_chunk = "data: [DONE]\n\n"
    response = MockResponse.new([content_chunk, done_chunk])
    tracker = Streaming::TimerTracker.new
    request_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    _, _perf, _sd = Streaming.consume_stream(response, tracker: tracker,
      ttft_timeout: 100, request_start: request_start)
    assert tracker.first_token, "first_token should be set"
  end

  def test_consume_stream_no_ttft_timeout_when_disabled
    ping_chunk = ": ping\n\n"
    response = MockResponse.new([ping_chunk])
    tracker = Streaming::TimerTracker.new
    request_start = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 1000

    Streaming.consume_stream(response, tracker: tracker, ttft_timeout: nil, request_start: request_start)
  end

  def test_consume_stream_ttft_check_before_yield
    ping_chunk = ": ping\n\n"
    response = MockResponse.new([ping_chunk])
    tracker = Streaming::TimerTracker.new
    request_start = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 100
    yielded = false

    assert_raises(HTTPSupport::TTFTTimeoutError) do
      Streaming.consume_stream(response, tracker: tracker, ttft_timeout: 5, request_start: request_start) do |_c, _cr, _n|
        yielded = true
      end
    end
    refute yielded, "block should not be called when TTFT times out"
  end

  def test_consume_stream_ttft_not_raised_after_first_token
    content_chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n"
    ping_chunk = ": ping\n\n"
    done_chunk = "data: [DONE]\n\n"
    response = MockResponse.new([content_chunk, ping_chunk, done_chunk])
    tracker = Streaming::TimerTracker.new
    # Deadline is in the past, but first_token is set on chunk 1.
    # Subsequent chunks should NOT trigger the timeout.
    request_start = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 100

    Streaming.consume_stream(response, tracker: tracker, ttft_timeout: 5, request_start: request_start)
    assert tracker.first_token, "first_token should be set"
  end

  def test_consume_stream_no_request_start_skips_ttft_check
    ping_chunk = ": ping\n\n"
    response = MockResponse.new([ping_chunk])
    tracker = Streaming::TimerTracker.new

    Streaming.consume_stream(response, tracker: tracker, ttft_timeout: 5, request_start: nil)
  end

  def test_consume_stream_proactive_timer_fires_on_no_data
    # When http is provided and no data arrives within ttft_timeout,
    # the timer closes the http connection and consume_stream raises
    # TTFTTimeoutError — even though no chunk ever arrived to trigger
    # the reactive check.
    http = SimpleMockHTTP.new
    blocking_response = MockBlockingResponse.new(http)
    tracker = Streaming::TimerTracker.new
    request_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    assert_raises(HTTPSupport::TTFTTimeoutError) do
      Streaming.consume_stream(blocking_response, tracker: tracker,
        ttft_timeout: 0.05, request_start: request_start, http: http)
    end
  end

  def test_consume_stream_proactive_timer_cancelled_on_first_token
    # Timer is cancelled as soon as first_token is set — no TTFTTimeoutError
    # even though ttft_timeout is very short.
    content_chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n"
    done_chunk = "data: [DONE]\n\n"
    response = MockResponse.new([content_chunk, done_chunk])
    tracker = Streaming::TimerTracker.new
    request_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    _, _perf, _sd = Streaming.consume_stream(response, tracker: tracker,
      ttft_timeout: 0.05, request_start: request_start, http: SimpleMockHTTP.new)
    assert tracker.first_token, "first_token should be set"
  end

  def test_consume_stream_ttft_timeout_with_real_net_http
    require "socket"
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server_thread = Thread.new do
      sock = server.accept
      while (line = sock.gets)
        break if line == "\r\n"
      end
      sock.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
      sock.flush
      sleep 5
    rescue IOError, Errno::EPIPE, Errno::ECONNRESET
      nil
    ensure
      begin
        sock&.close
      rescue IOError
        nil
      end
    end
    http = Net::HTTP.new("127.0.0.1", port)
    http.open_timeout = 2
    http.read_timeout = 5
    tracker = Streaming::TimerTracker.new
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    http.start
    begin
      raised = nil
      begin
        http.request(Net::HTTP::Get.new("/stream")) do |response|
          Streaming.consume_stream(response, tracker: tracker,
            ttft_timeout: 0.2, request_start: started, http: http)
        end
      rescue HTTPSupport::TTFTTimeoutError => e
        raised = e
      end
      assert_kind_of HTTPSupport::TTFTTimeoutError, raised
    ensure
      begin
        http.finish if http.started?
      rescue IOError
        nil
      end
      begin
        server.close
      rescue IOError
        nil
      end
      server_thread.kill
      server_thread.join(1)
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator elapsed, :<, 1.5, "TTFT timer must abort the blocked read promptly (took #{elapsed.round(2)}s)"
  end

  def test_consume_stream_does_not_mask_eof_after_first_token
    http = FinishOnlyHTTP.new
    response = SlowChunkThenEofResponse.new(http)
    tracker = Streaming::TimerTracker.new
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    assert_raises(EOFError) do
      Streaming.consume_stream(response, tracker: tracker,
        ttft_timeout: 0.05, request_start: started, http: http)
    end
    assert http.finished, "timer must have fired through finish before the chunk arrived"
    assert tracker.first_token, "chunk must have been processed before the EOF"
  end

  def test_parse_chunk_detects_responses_output_text_delta
    chunk = 'data: {"type":"response.output_text.delta","delta":"Hello"}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.has_responses_delta
    assert cr.has_content
    refute cr.is_responses
  end

  def test_parse_chunk_reasoning_delta_not_thinking_without_env
    chunk = 'data: {"type":"response.reasoning_text.delta","delta":"Hmm..."}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    refute cr.has_thinking
    assert cr.has_responses_delta
  end

  def test_parse_chunk_reasoning_delta_thinking_with_env
    old = ENV["RESPONSES_ENABLE_THINKING_TRACKING"]
    ENV["RESPONSES_ENABLE_THINKING_TRACKING"] = "1"
    chunk = 'data: {"type":"response.reasoning_text.delta","delta":"Hmm..."}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.has_thinking
  ensure
    if old.nil?
      ENV.delete("RESPONSES_ENABLE_THINKING_TRACKING")
    else
      ENV["RESPONSES_ENABLE_THINKING_TRACKING"] = old
    end
  end

  def test_parse_chunk_responses_completed_nested_usage
    usage = {"output_tokens" => 7, "input_tokens" => 3}
    chunk = 'data: {"type":"response.completed","response":{"usage":' + usage.to_json + "}}" + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.is_responses
    assert_equal usage, cr.usage
  end

  def test_parse_chunk_responses_completed_top_level_usage
    usage = {"output_tokens" => 5, "input_tokens" => 2}
    chunk = 'data: {"type":"response.completed","usage":' + usage.to_json + "}" + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.is_responses
    assert_equal usage, cr.usage
  end

  def test_parse_chunk_responses_completed_null_usage_not_responses
    chunk = 'data: {"type":"response.completed","response":{"usage":null}}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    refute cr.is_responses
    assert_nil cr.usage
  end

  def test_parse_chunk_responses_output_item_done_sets_delta
    chunk = 'data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message"}}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.has_responses_delta
  end

  def test_parse_chunk_chat_chunk_no_responses_flags
    chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"world\"}}]}\n\n"
    cr = Streaming.parse_chunk(chunk)
    refute cr.is_responses
    refute cr.has_responses_delta
  end

  def test_parse_chunk_responses_failed_is_responses_with_top_level_usage
    chunk = 'data: {"type":"response.failed","usage":{"output_tokens":1}}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.is_responses
    assert_equal({"output_tokens" => 1}, cr.usage)
  end

  def test_parse_chunk_event_line_semantics_event_types_detected
    chunk = "event: response.created\ndata: {\"type\":\"response.created\"}\n\n" \
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"Hi\"}\n\n" \
            "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"output_tokens\":2}}}\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.is_responses
    assert cr.has_responses_delta
    assert cr.has_content
    assert_equal({"output_tokens" => 2}, cr.usage)
  end

  def test_parse_chunk_event_line_semantics_detects_delta_on_event_line_only
    chunk = "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"Bo\"}\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.has_responses_delta
    assert cr.has_content
  end

  def test_parse_chunk_event_line_requires_data_type_to_match
    chunk = "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{}}\n\n"
    cr = Streaming.parse_chunk(chunk)
    refute cr.is_responses, "event-line-only terminal events without usage are not Responses-evidence"
  end

  def test_parse_chunk_output_text_done_counts_as_delta
    chunk = "event: response.output_text.done\ndata: {\"type\":\"response.output_text.done\",\"text\":\"Hi\"}\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.has_responses_delta
    assert cr.has_content
  end

  def test_parse_chunk_completed_with_crlf
    chunk = "event: response.completed\r\ndata: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"output_tokens\":9}}}\r\n\r\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.is_responses
    assert_equal({"output_tokens" => 9}, cr.usage)
  end

  def test_parse_chunk_completed_with_nulls_has_no_responses_flags
    chunk = "\u0000data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"output_tokens\":3}}}"
    cr = Streaming.parse_chunk(chunk)
    refute cr.is_responses
    refute cr.has_responses_delta
  end

  def test_parse_chunk_with_only_containers_has_no_response_state
    chunk = "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r1\"}}\n\n"
    cr = Streaming.parse_chunk(chunk)
    refute cr.is_responses
    refute cr.has_responses_delta
  end

  def test_parse_chunk_output_item_added_does_not_overwrite_delta_flags
    chunk = "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Hello\"}]}}\n\n"
    cr = Streaming.parse_chunk(chunk)
    refute cr.has_responses_delta
    refute cr.has_content, "container-embedded text is not token output"
  end

  def test_parse_chunk_alias_style_chat_type_ignored_without_rewrite_flag
    chunk = "data: {\"id\":\"c1\",\"type\":\"chat.completion.chunk\",\"choices\":[{\"delta\":{}}]}\n\n"
    cr = Streaming.parse_chunk(chunk)
    refute cr.is_responses
    refute cr.has_responses_delta
    refute cr.has_content
  end

  def test_parse_chunk_responses_evidence_on_containers
    created = "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r1\"}}\n\n"
    cr = Streaming.parse_chunk(created)
    assert cr.responses_evidence
    refute cr.has_responses_delta
    refute cr.is_responses
  end

  def test_parse_chunk_responses_evidence_on_event_line
    chunk = "event: response.created\ndata: {\"type\":\"response.created\"}\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.responses_evidence
  end

  def test_parse_chunk_usage_wins_over_no_usage_terminal
    completed_with = 'data: {"type":"response.completed","response":{"usage":{"output_tokens":3}}}' + "\n\n"
    later_no_usage = 'data: {"type":"response.completed","response":{"usage":null}}' + "\n\n"
    cr = Streaming.parse_chunk(completed_with + later_no_usage)
    assert cr.is_responses
    assert_equal({"output_tokens" => 3}, cr.usage, "null usage later in the chunk must not clobber a parsed hash")
  end

  # --- metric accuracy regressions ---

  def test_parse_chunk_ignores_empty_reasoning_fields
    chunk = 'data: {"choices":[{"delta":{"role":"assistant","reasoning_content":"","thinking":"","reasoning":"","content":""}}]}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    refute cr.has_thinking, "empty reasoning fields are not tokens and must not start TTFT"
    refute cr.has_content
  end

  def test_parse_chunk_ignores_empty_tool_calls_array
    chunk = 'data: {"choices":[{"delta":{"role":"assistant","content":"","tool_calls":[]}}]}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    refute cr.has_tool_call, "an empty tool_calls array is not output"
    refute cr.has_content, "an empty tool_calls array must not start TTFT"
  end

  def test_parse_chunk_detects_content_starting_with_closing_brace
    chunk = 'data: {"choices":[{"delta":{"content":"}"}}]}' + "\n\n"
    cr = Streaming.parse_chunk(chunk)
    assert cr.has_content, "a code token like } is real output"
  end

  def test_compute_tps_integer_inputs_uses_float_division
    assert_equal 27.0, Streaming.compute_tps(55, 0, 2)
  end

  def test_extract_token_counts_groq_integer_timing_uses_float_division
    usage = {"completion_tokens" => 55, "completion_time" => 2}
    result = Streaming.extract_token_counts(usage)
    assert_equal 27.5, result[:server_tps]
  end

  def test_trusted_server_window_requires_duration_or_token_count
    assert Streaming.trusted_server_window?(100, 0.08), "large token count trusts a server-measured short window"
    refute Streaming.trusted_server_window?(10, 0.08), "few tokens need the minimum duration"
    assert Streaming.trusted_server_window?(10, Streaming::MIN_TPS_DURATION)
    refute Streaming.trusted_server_window?(100, 0)
    refute Streaming.trusted_server_window?(100, nil)
  end

  def test_extract_token_counts_rejects_short_groq_completion_window
    usage = {"completion_tokens" => 10, "completion_time" => 0.02}
    assert_nil Streaming.extract_token_counts(usage)[:server_tps]
  end

  def test_extract_token_counts_accepts_short_groq_window_with_enough_tokens
    usage = {"completion_tokens" => 100, "completion_time" => 0.08}
    assert_equal 1250.0, Streaming.extract_token_counts(usage)[:server_tps]
  end

  def test_extract_token_counts_rejects_tokens_per_second_with_short_implied_window
    usage = {"completion_tokens" => 10, "tokens_per_second" => 5000.0}
    assert_nil Streaming.extract_token_counts(usage)[:server_tps]
  end

  def test_extract_token_counts_accepts_tokens_per_second_with_adequate_implied_window
    usage = {"completion_tokens" => 10, "tokens_per_second" => 100.0}
    assert_equal 100.0, Streaming.extract_token_counts(usage)[:server_tps]
  end

  def test_extract_token_counts_accepts_short_tokens_per_second_window_with_enough_tokens
    usage = {"completion_tokens" => 100, "tokens_per_second" => 5000.0}
    assert_equal 5000.0, Streaming.extract_token_counts(usage)[:server_tps]
  end

  def test_extract_token_counts_single_token_reports_no_server_tps
    cases = [
      [{"completion_tokens" => 1, "completion_time" => 0.5}, {}],
      [{"completion_tokens" => 1, "tokens_per_second" => 2.0}, {}],
      [{"completion_tokens" => 1}, {perf_metrics: {"generation-duration" => 0.5}}],
      [{"completion_tokens" => 1}, {server_duration: 2.0, ttft: 0.5}]
    ]
    cases.each do |usage, options|
      assert_nil Streaming.extract_token_counts(usage, **options)[:server_tps], "single token must not report server TPS"
    end
  end

  def test_extract_token_counts_coerces_string_timing_fields
    usage = {
      "completion_tokens" => 100,
      "completion_time" => "2.5",
      "prompt_time" => "0.2",
      "queue_time" => "0.05"
    }
    result = Streaming.extract_token_counts(usage)
    assert_equal 40.0, result[:server_tps]
    assert_equal 0.25, result[:server_ttft]
  end

  def test_extract_token_counts_fireworks_processing_time_fallback
    usage = {"completion_tokens" => 100}
    perf = {"server-processing-time" => 2.3, "server-time-to-first-token" => 0.3}
    result = Streaming.extract_token_counts(usage, perf_metrics: perf)
    assert_equal 49.5, result[:server_tps], "99 decode intervals / (2.3 - 0.3)s decode time"
    assert_equal 0.3, result[:server_ttft]
  end

  def test_extract_token_counts_fireworks_processing_time_rejects_short_decode_window
    usage = {"completion_tokens" => 100}
    perf = {"server-processing-time" => 0.302, "server-time-to-first-token" => 0.3}
    assert_nil Streaming.extract_token_counts(usage, perf_metrics: perf)[:server_tps]
  end

  def test_extract_token_counts_energy_integer_duration_uses_float_division
    usage = {"completion_tokens" => 56}
    result = Streaming.extract_token_counts(usage, server_duration: 2, ttft: 0)
    assert_equal 27.5, result[:server_tps]
  end

  def test_build_stream_result_hidden_reasoning_uses_observed_content_tps
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1000.1)
    tracker.record_content(1000.5)

    # 40 reasoning tokens were counted in usage but never streamed, so there
    # is no total rate to measure; record_metrics scores content_tps instead.
    usage = {"completion_tokens" => 100, "completion_tokens_details" => {"reasoning_tokens" => 40}}
    result = handler.build_stream_result("[test-hidden]", tracker, usage)

    assert_nil result[:total_tps]
    assert_equal 147.5, result[:content_tps], "59 decode intervals / 0.4s"
  end

  def test_parse_chunk_detects_inline_think_tag
    ["<think>\\nplan", "\\n<think>", "\\u003cthink\\u003e"].each do |text|
      cr = Streaming.parse_chunk('data: {"choices":[{"delta":{"content":"' + text + '"}}]}' + "\n\n")
      assert cr.has_thinking, text
      assert cr.has_content, text
    end
    refute Streaming.parse_chunk('data: {"choices":[{"delta":{"content":"I think so"}}]}' + "\n\n").has_thinking
  end

  def test_build_stream_result_inline_think_uses_full_window
    tracker = Streaming::TimerTracker.new
    response = DelayedMockResponse.new([
      'data: {"choices":[{"delta":{"content":"\u003cthink\u003e\n"}}]}' + "\n\n",
      'data: {"choices":[{"delta":{"content":"answer"}}]}' + "\n\n"
    ], delay: 0.15)
    Streaming.consume_stream(response, tracker: tracker)
    usage = {"completion_tokens" => 900, "completion_tokens_details" => {"reasoning_tokens" => 800}}
    result = BuildStreamResultHarness.new(tracker.first_token).build_stream_result("[t]", tracker, usage)
    assert result[:total_tps], "full-window TPS should be computed for inline thinking"
    assert_equal Streaming.compute_tps(900, tracker.first_token, tracker.last_any_token), result[:total_tps]
  end

  def test_build_stream_result_energy_uses_decode_window
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1000.5)
    tracker.record_content(1001.0)

    usage = {"completion_tokens" => 101}
    result = handler.build_stream_result("[test-energy]", tracker, usage, server_duration: 2.5)

    # arrival TTFT 0.5s -> decode window 2.0s; 100 intervals / 2.0s = 50.0.
    assert_equal 50.0, result[:total_tps]
  end

  def test_build_stream_result_energy_arrival_ttft_never_shrinks_below_observed_window
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1001.05)
    tracker.record_content(1002.05)

    usage = {"completion_tokens" => 101}
    result = handler.build_stream_result("[test-energy-arrival]", tracker, usage, server_duration: 1.2)

    # Arrival TTFT is 1.05s and the observed token span is 1.0s; the energy
    # duration is 1.2s. The decode window must stay at 1.0s, not 1.2 - 1.05.
    assert_equal 100.0, result[:total_tps]
  end

  def test_build_stream_result_energy_hidden_reasoning_uses_total_duration
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1000.5)
    tracker.record_content(1000.6)

    # Reasoning tokens were counted but not streamed. The total energy
    # duration covers all completion tokens, so use completion / sd.
    usage = {"completion_tokens" => 100, "completion_tokens_details" => {"reasoning_tokens" => 40}}
    result = handler.build_stream_result("[test-energy-hidden]", tracker, usage, server_duration: 2.5)

    assert_equal 40.0, result[:total_tps]
  end

  def test_build_stream_result_energy_hidden_reasoning_with_server_ttft_uses_decode_window
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1000.2)
    tracker.record_content(1000.7)

    usage = {"completion_tokens" => 151, "completion_tokens_details" => {"reasoning_tokens" => 120}, "prompt_time" => 0.1, "queue_time" => 0.0}
    result = handler.build_stream_result("[test-energy-hidden-server-ttft]", tracker, usage, server_duration: 1.6)

    # Server TTFT 0.1s -> decode window 1.5s; 150 intervals / 1.5s = 100.0.
    assert_equal 100.0, result[:total_tps]
  end

  def test_build_stream_result_energy_short_reply_uses_total_duration
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1000.2)
    tracker.record_content(1000.35)

    # Two network writes: the observed span misses decode time. With an
    # arrival TTFT, the energy branch uses the total duration instead.
    usage = {"completion_tokens" => 30}
    result = handler.build_stream_result("[test-energy-short]", tracker, usage, server_duration: 0.4)

    assert_equal 75.0, result[:total_tps]
  end

  def test_build_stream_result_energy_streamed_reasoning_uses_decode_window
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_thinking(1001.0)
    tracker.record_content(1002.0)
    tracker.record_content(1003.0)

    usage = {"completion_tokens" => 201, "completion_tokens_details" => {"reasoning_tokens" => 100}}
    result = handler.build_stream_result("[test-energy-streamed-reasoning]", tracker, usage, server_duration: 3.0)

    # Streamed thinking means arrival TTFT is the start of generation.
    assert_equal 100.0, result[:total_tps]
  end

  def test_extract_token_counts_energy_prefers_server_ttft_over_arrival_ttft
    usage = {"completion_tokens" => 101, "prompt_time" => 0.5, "queue_time" => 0.0}
    result = Streaming.extract_token_counts(usage, server_duration: 2.5, ttft: 1.5)
    assert_equal 50.0, result[:server_tps], "server TTFT 0.5s -> 100 intervals / 2.0s"
  end

  def test_build_stream_result_hidden_reasoning_leaves_groq_timing_alone
    handler = BuildStreamResultHarness.new(1000.0)
    tracker = Streaming::TimerTracker.new
    tracker.record_content(1000.1)
    tracker.record_content(1000.5)

    usage = {"completion_tokens" => 100, "completion_tokens_details" => {"reasoning_tokens" => 40}, "completion_time" => 2.0}
    result = handler.build_stream_result("[test-hidden-groq]", tracker, usage)

    assert_equal 50.0, result[:total_tps]
  end

  def test_parse_chunk_reasoning_summary_is_not_content
    [
      {"type" => "response.reasoning_summary_text.done", "text" => "Plan"},
      {"type" => "response.reasoning_summary_part.done", "part" => {"type" => "summary_text", "text" => "Plan"}}
    ].each do |event|
      cr = Streaming.parse_chunk("event: #{event["type"]}\ndata: #{event.to_json}\n\n")
      refute cr.has_content, event["type"]
      assert cr.responses_evidence
    end
  end

  def test_parse_chunk_reasoning_summary_counts_as_thinking_when_tracked
    previous = ENV["RESPONSES_ENABLE_THINKING_TRACKING"]
    ENV["RESPONSES_ENABLE_THINKING_TRACKING"] = "1"
    event = {"type" => "response.reasoning_summary_text.delta", "delta" => "Plan"}
    cr = Streaming.parse_chunk("event: #{event["type"]}\ndata: #{event.to_json}\n\n")
    assert cr.has_thinking
    refute cr.has_content
  ensure
    ENV["RESPONSES_ENABLE_THINKING_TRACKING"] = previous
  end

  def test_extract_token_counts_derived_fireworks_time_needs_enough_tokens
    perf = {"server-processing-time" => 0.302, "server-time-to-first-token" => 0.3}
    assert_nil Streaming.extract_token_counts({"completion_tokens" => 1}, perf_metrics: perf)[:server_tps]
  end

  def test_parse_chunk_energy_string_duration
    assert_equal 2.5, Streaming.parse_chunk(%(: energy {"duration_seconds": "2.5"}\n\n)).server_duration
  end

  def test_extract_token_counts_coerces_tokens_per_second_string
    assert_equal 41.5, Streaming.extract_token_counts({"completion_tokens" => 10, "tokens_per_second" => "41.5"})[:server_tps]
  end

  def test_extract_token_counts_fireworks_generation_duration_integer_and_string
    [2, "2"].each do |dur|
      result = Streaming.extract_token_counts({"completion_tokens" => 55}, perf_metrics: {"generation-duration" => dur, "server-time-to-first-token" => "0.3"})
      assert_equal 27.5, result[:server_tps]
      assert_equal 0.3, result[:server_ttft]
    end
  end

  def test_extract_token_counts_fireworks_string_processing_time
    perf = {"server-processing-time" => "2.3", "server-time-to-first-token" => "0.3"}
    assert_equal 49.5, Streaming.extract_token_counts({"completion_tokens" => 100}, perf_metrics: perf)[:server_tps]
  end

  def test_extract_token_counts_fireworks_rejects_short_generation_window
    perf = {"generation-duration" => 0.02, "server-time-to-first-token" => 0.01}
    assert_nil Streaming.extract_token_counts({"completion_tokens" => 10}, perf_metrics: perf)[:server_tps]
  end

  def test_extract_token_counts_accepts_short_fireworks_window_with_enough_tokens
    perf = {"generation-duration" => 0.02, "server-time-to-first-token" => 0.01}
    assert_equal 5000.0, Streaming.extract_token_counts({"completion_tokens" => 100}, perf_metrics: perf)[:server_tps]
  end

  def test_parse_chunk_detects_text_starting_with_closing_brace
    assert Streaming.parse_chunk('data: {"choices":[{"text":"}"}]}' + "\n\n").has_content
  end

  def test_parse_chunk_completed_reasoning_payloads_are_not_content
    {
      "response.output_item.done" => {"item" => {"type" => "reasoning", "summary" => [{"type" => "summary_text", "text" => "Plan"}]}},
      "response.content_part.done" => {"part" => {"type" => "reasoning_text", "text" => "Plan"}},
      "response.reasoning_text.done" => {"text" => "Plan"},
      "response.reasoning_summary_text.done" => {"text" => "Plan"}
    }.each do |type, payload|
      # The type can arrive in the payload or on the event: line only.
      ["data: #{payload.merge("type" => type).to_json}\n\n", "event: #{type}\ndata: #{payload.to_json}\n\n"].each do |chunk|
        cr = Streaming.parse_chunk(chunk)
        refute cr.has_content, chunk
        assert cr.responses_evidence, chunk
      end
    end
  end

  def test_parse_chunk_completed_reasoning_item_keeps_delta_and_answer
    item = {"type" => "response.output_item.done", "item" => {"type" => "reasoning", "summary" => [{"type" => "summary_text", "text" => "Plan"}]}}
    answer = {"type" => "response.output_text.delta", "delta" => "Hi"}
    assert Streaming.parse_chunk("data: #{item.to_json}\n\n").has_responses_delta
    assert Streaming.parse_chunk("data: #{item.to_json}\n\ndata: #{answer.to_json}\n\n").has_content
    message = {"type" => "response.output_item.done", "item" => {"type" => "message", "content" => [{"type" => "output_text", "text" => "Hi"}]}}
    assert Streaming.parse_chunk("data: #{message.to_json}\n\n").has_content
  end
end
# --- Mock helpers ---

class MockResponse
  def initialize(chunks)
    @chunks = chunks
  end

  def read_body
    @chunks.each { |c| yield c }
  end
end

class DelayedMockResponse < MockResponse
  def initialize(chunks, delay:)
    super(chunks)
    @delay = delay
  end

  def read_body
    @chunks.each_with_index do |c, i|
      sleep @delay if i > 0
      yield c
    end
  end
end

class SimpleMockHTTP
  def initialize
    @closed = false
  end

  def finish
    @closed = true
  end

  def closed?
    @closed
  end
end

class MockBlockingResponse
  def initialize(http)
    @http = http
  end

  def read_body
    loop do
      sleep 0.01
      break if @http.closed?
    end
    raise IOError, "closed stream"
  end
end

class FinishOnlyHTTP
  attr_reader :finished

  def initialize
    @finished = false
  end

  def finish
    @finished = true
  end
end

class SlowChunkThenEofResponse
  def initialize(http)
    @http = http
  end

  def read_body
    sleep 0.01 until @http.finished
    yield "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n"
    raise EOFError, "end of file reached"
  end
end

class MockHTTPResponse
  attr_reader :code, :body

  def initialize(code, body)
    @code = code
    @body = body
  end

  def read_body
    yield @body
  end

  def is_a?(klass)
    klass.name == "Net::HTTPSuccess" && @code == "200"
  end

  def [](_key)
    nil
  end
end

class MockHTTP
  def initialize(response)
    @response = response
  end

  def request(_req)
    yield @response
  end
end

class BuildStreamResultHarness
  include Streaming

  attr_reader :settings

  def initialize(request_start)
    @request_start = request_start
    logger = NullLogger.new
    @settings = Struct.new(:logger).new(logger)
  end
end
