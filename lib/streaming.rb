# frozen_string_literal: true

require "json"

module Streaming
  NEGATIVE_TOKEN_WARNED = {}
  # Minimum elapsed time (seconds) over which a TPS estimate is trusted.
  # Shorter windows are dominated by timing jitter, chunk batching and
  # provider timing quantization, which produces unrealistically high rates
  # from a handful of tokens.
  MIN_TPS_DURATION = 0.1
  # Below this completion-token count, the arrival-window TPS fallback
  # (observed tokens / chunk-arrival span) is mostly network jitter, not
  # decode throughput. Suppress it so short requests don't feed noise into
  # the provider scorer. Server-side timing is gated by MIN_TPS_DURATION,
  # unless the server measured a large enough token count directly.
  MIN_ARRIVAL_TPS_TOKENS = 50
  NEGATIVE_TOKEN_LOCK = Mutex.new

  # A server-reported duration carries no network jitter, so a short window
  # is still trustworthy once the token count is large enough. Derived
  # windows (subtracting two clocks) must clear MIN_TPS_DURATION outright.
  def self.trusted_server_window?(tokens, seconds)
    seconds && seconds > 0 && (seconds >= MIN_TPS_DURATION || tokens.to_i >= MIN_ARRIVAL_TPS_TOKENS)
  end

  def self.reset_negative_token_warnings!
    NEGATIVE_TOKEN_LOCK.synchronize { NEGATIVE_TOKEN_WARNED.clear }
  end

  def self.note_negative_content_once(provider_key)
    NEGATIVE_TOKEN_LOCK.synchronize do
      return false if NEGATIVE_TOKEN_WARNED[provider_key]
      NEGATIVE_TOKEN_WARNED[provider_key] = true
    end
    true
  end

  THINKING_PATTERNS = [
    /(?:^|[^a-zA-Z_])"reasoning_content"\s*:\s*"[^"]/,
    /(?:^|[^a-zA-Z_])"thinking"\s*:\s*"[^"]/,
    /(?:^|[^a-zA-Z_])"reasoning"\s*:\s*"[^"]/,
    # Providers such as MiniMax on Tencent TokenHub stream reasoning inline
    # inside content as <think>...</think> while still reporting
    # reasoning_tokens. Some JSON encoders escape "<" as \u003c.
    /(?:^|[^a-zA-Z_])"(?:content|text)"\s*:\s*"(?:\s|\\[nrt])*(?:<|\\u003c)think/i
  ].freeze
  CONTENT_PATTERNS = [
    /(?:^|[^a-zA-Z_])"content"\s*:\s*"[^"]/,
    /(?:^|[^a-zA-Z_])"text"\s*:\s*"[^"]/
  ].freeze
  # Completed Responses events repeat the reasoning in a "text" field that
  # CONTENT_PATTERNS would otherwise read as answer output.
  REASONING_PAYLOAD_PATTERN = /"type"\s*:\s*"reasoning(?:_text)?"|(?:^event:\s*|"type"\s*:\s*")response\.reasoning_\w+\.done/
  # Require at least one tool-call object inside the array: providers often
  # include an empty `"tool_calls":[]` in role/finish deltas, which must not
  # be mistaken for output tokens (it would otherwise set TTFT early).
  TOOL_CALL_PATTERN = /(?:^|[^a-zA-Z_])"tool_calls"\s*:\s*\[\s*\{/
  USAGE_STRING = '"usage"'
  RESPONSES_PREFIX_STRING = '"response.'
  RESPONSES_EVENT_LINE_STRING = "event: response."
  RESPONSES_RESPONSE_EVENT_TYPES = %w[response.failed response.incomplete response.completed].freeze
  RESPONSES_NOTIFY_EVENT_TYPES = %w[response.output_text.delta response.reasoning_text.delta response.output_item.done].freeze
  # With event: line semantics (optional under the SSE spec; OpenAI sends
  # both `event:` and data `type`), event-shaped providers may replace a
  # `response.reasoning_text.delta` or `response.output_text.delta` with a
  # lone `*_text.done` event when the delta is empty or for the final
  # flush. Treat them as content/thinking deltas so a stream that only
  # emits them is not misdetected as empty.
  RESPONSES_DELTA_EVENT_TYPES = %w[response.output_text.done response.reasoning_text.done].freeze
  RESPONSES_SUMMARY_EVENT_TYPES = %w[response.reasoning_summary_text.delta response.reasoning_summary_text.done].freeze
  # Containers whose `data:` payloads embed nested `content`/`text` fields
  # that the flat-line CONTENT_PATTERNS heuristics below would otherwise
  # misread as token output. When a chunk holds only containers (no real
  # delta event), classification is rolled back so terminal/announce
  # chunks don't pollute the tracker or the synthetic-termination logic.
  RESPONSES_CONTAINER_EVENT_TYPES = %w[
    response.created response.in_progress response.completed response.failed
    response.output_item.added response.output_item.done response.content_part.added
    response.reasoning_summary_text.done response.reasoning_summary_part.done
  ].freeze

  ChunkResult = Struct.new(:usage, :has_thinking, :has_content, :has_tool_call, :perf_metrics, :server_duration, :is_responses, :has_responses_delta, :responses_evidence, :has_responses_terminal)

  # Single classifier shared by the event:-line scan and the data:-payload
  # scan so both agree on delta/content/thinking semantics. Returns :delta
  # for output-bearing events, :terminal for response-lifecycle events, nil
  # otherwise. Any `response.*` type sets responses_evidence (the stream is
  # definitively a Responses stream, delta or not).
  def self.classify_responses_type!(result, type)
    return unless type.is_a?(String) && type.start_with?("response.")
    result.responses_evidence = true
    if RESPONSES_RESPONSE_EVENT_TYPES.include?(type)
      result.has_responses_terminal = true
      return :terminal
    end
    # Reasoning summaries carry a "text" field that the flat-line content
    # patterns would otherwise treat as answer output. They are thinking
    # only when reasoning tracking is enabled; do not return :delta here
    # because that would change the synthetic-termination logic.
    if RESPONSES_SUMMARY_EVENT_TYPES.include?(type)
      result.has_thinking = true if ENV["RESPONSES_ENABLE_THINKING_TRACKING"] == "1"
      return
    end
    return unless RESPONSES_NOTIFY_EVENT_TYPES.include?(type) || RESPONSES_DELTA_EVENT_TYPES.include?(type)
    case type
    when "response.output_text.delta", "response.output_text.done"
      result.has_content = true
    when "response.reasoning_text.delta", "response.reasoning_text.done"
      result.has_thinking = true if ENV["RESPONSES_ENABLE_THINKING_TRACKING"] == "1"
    end
    result.has_responses_delta = true
    :delta
  end

  class TimerTracker
    attr_reader :first_token, :first_thinking, :last_thinking,
      :first_content, :last_content, :last_any_token,
      :thinking_detected, :content_detected

    def initialize
      @first_token = nil
      @first_thinking = nil
      @last_thinking = nil
      @first_content = nil
      @last_content = nil
      @last_any_token = nil
      @thinking_detected = false
      @content_detected = false
    end

    def record_thinking(now)
      @last_thinking = now
      @last_any_token = now
      unless @thinking_detected
        @thinking_detected = true
        @first_thinking ||= now
        @first_token ||= now
      end
    end

    def record_content(now)
      @last_content = now
      @last_any_token = now
      unless @content_detected
        @content_detected = true
        @first_content ||= now
        @first_token ||= now
      end
    end
  end

  PERF_METRICS_STRING = '"perf_metrics"'
  ENERGY_COMMENT_PREFIX = ": energy"
  ENERGY_PREFIX_RE = /\A#{Regexp.escape(ENERGY_COMMENT_PREFIX)}\s*/

  def self.parse_chunk(chunk)
    result = ChunkResult.new(nil, false, false, false, nil, nil, false, false, false, false)

    # vLLM energy comment line: ": energy {"duration_seconds": 1.234, ...}"
    # This is an SSE comment line (not a data: line) that contains the
    # server-side total request duration. Used as a fallback for server_tps
    # when the provider doesn't report tokens_per_second.
    if chunk.include?(ENERGY_COMMENT_PREFIX)
      chunk.split("\n").each do |line|
        next unless line.start_with?(ENERGY_COMMENT_PREFIX)
        json_part = line.sub(ENERGY_PREFIX_RE, "").strip
        begin
          energy = JSON.parse(json_part)
          duration = coerce_number(energy["duration_seconds"])
          result.server_duration = duration if duration && duration > 0
        rescue JSON::ParserError
          next
        end
      end
    end

    if chunk.include?(USAGE_STRING) || chunk.include?(PERF_METRICS_STRING) || chunk.include?(RESPONSES_PREFIX_STRING) || chunk.include?(RESPONSES_EVENT_LINE_STRING)
      chunk.scan(/^event:\s*([^\r\n]+)/).each do |e|
        classify_responses_type!(result, e.first.strip)
      end

      notify_seen = false
      container_payload = false
      chunk.scan(/^(?:event:\s*|data:\s*)(?:data:\s+)?([^\r\n]+)/).each do |raw|
        line = raw.first.strip
        next if line == "[DONE]" || line.empty?
        next unless line.start_with?("{")
        begin
          data = JSON.parse(line)
          type = data.is_a?(Hash) ? data["type"] : nil
          container_payload = true if type.is_a?(String) && RESPONSES_CONTAINER_EVENT_TYPES.include?(type)
          case classify_responses_type!(result, type)
          when :terminal
            # Real OpenAI nests usage under the event's `response` field
            # ({"type":"response.completed","response":{"usage":{...}}}); some
            # providers place it top-level. Accept both. `is_responses` is
            # usage-tied: a terminal event without a usage block is not
            # treated as Responses-evidence by the synthetic-event logic.
            usage = if data["usage"].is_a?(Hash)
              data["usage"]
            else
              (data["response"].is_a?(Hash) ? data["response"]["usage"] : nil)
            end
            if usage.is_a?(Hash)
              result.usage = usage
              result.is_responses = true
            end
          when :delta
            notify_seen = true
          end
          # Last-seen-wins for Hash usage blocks. Never store a non-Hash
          # "usage" value (some providers emit `"usage": null` or a string):
          # extract_token_counts would crash on it, and a Hash must never be
          # clobbered by a later terminal event that carried no usage.
          if data.key?("usage") && data["usage"].is_a?(Hash)
            result.usage = data["usage"]
          end
          if data.key?("perf_metrics")
            result.perf_metrics = data["perf_metrics"]
          end
          break if result.usage && result.perf_metrics
        rescue JSON::ParserError
          next
        end
      end

      container_only = container_payload && !notify_seen
      if container_only
        # Container events in `data:` payloads (some providers embed their
        # `event:` types into `data:` instead) carry nested content fields
        # that the pattern heuristics below would otherwise misinterpret
        # as token output. Only flat-line classification is adjusted here —
        # actual delta events are announce-y and set their own flags.
        result.has_responses_delta = false
        result.has_content = false
        result.has_tool_call = false
      end
    end
    unless container_only
      result.has_thinking ||= THINKING_PATTERNS.any? { |r| chunk.match?(r) }

      if chunk.match?(TOOL_CALL_PATTERN)
        result.has_tool_call = true
        result.has_content = true
      elsif !chunk.match?(REASONING_PAYLOAD_PATTERN)
        result.has_content ||= CONTENT_PATTERNS.any? { |r| chunk.match?(r) }
      end
    end

    result
  end

  # Coerces provider-supplied usage fields to numbers. Some providers send
  # token counts as strings ("completion_tokens": "42"); anything that is
  # not a plain number is dropped rather than crashing the stream.
  def self.coerce_number(value)
    return value if value.is_a?(Numeric)
    return nil unless value.is_a?(String) && /\A-?\d+(?:\.\d+)?\z/.match?(value.strip)
    value.include?(".") ? value.to_f : value.to_i
  end

  def self.extract_token_counts(usage_data, perf_metrics: nil, server_duration: nil, ttft: nil, arrival_window: nil, thinking_streamed: false)
    unless usage_data.is_a?(Hash)
      return {completion: nil, thinking: 0, content: nil, content_clamped: false,
              server_tps: nil, server_ttft: nil, server_tps_source: nil}
    end
    completion = coerce_number(usage_data.dig("completion_tokens") || usage_data.dig("output_tokens"))
    thinking = coerce_number(usage_data.dig("completion_tokens_details", "reasoning_tokens") ||
      usage_data.dig("output_tokens_details", "reasoning_tokens") ||
      usage_data.dig("reasoning_tokens")) || 0
    raw_content = completion ? completion - thinking : nil
    clamped = !raw_content.nil? && raw_content < 0
    content = clamped ? 0 : raw_content

    # Server-side timing — matches provider dashboards when available.
    # Timing fields are coerced like token counts (some providers send them
    # as strings) and divisions always use floats: integer completion counts
    # divided by an integer second value would otherwise truncate
    # (e.g. 55 tokens / 2s => 27 instead of 27.5, 1 / 2 => 0).
    server_tps = nil
    server_ttft = nil
    server_tps_source = nil

    # Groq: usage["completion_time"] (decode-only seconds) + prompt_time/queue_time.
    # Groq's own formula is output_tokens / completion_time. A server-reported
    # window is trusted outright once the token count is large enough.
    if completion && completion > 1
      groq_completion_time = coerce_number(usage_data["completion_time"])
      if trusted_server_window?(completion, groq_completion_time)
        server_tps = (completion.to_f / groq_completion_time).round(1)
        server_tps_source = :groq
      end
    end

    groq_prompt_time = coerce_number(usage_data["prompt_time"])
    groq_queue_time = coerce_number(usage_data["queue_time"])
    if groq_prompt_time && groq_queue_time
      server_ttft = (groq_prompt_time.to_f + groq_queue_time).round(3)
    end

    # Generic: usage["tokens_per_second"] — decode-only rate reported by
    # DeepSeek, Kimi (Moonshot), and other vLLM-based/OpenAI-compatible providers.
    # This is the closest to what provider dashboards display. Reject rates
    # whose implied measurement window is too short for the token count.
    if server_tps.nil? && completion && completion > 1
      tps_field = coerce_number(usage_data["tokens_per_second"])
      if tps_field && tps_field > 0 && trusted_server_window?(completion, completion.to_f / tps_field)
        server_tps = tps_field.to_f.round(1)
        server_tps_source = :tokens_per_second
      end
    end

    # Fireworks: perf_metrics["generation-duration"] + server-time-to-first-token.
    # Standard (non-dedicated) deployments only report server-processing-time
    # (total request time), so derive generation time from it by subtracting
    # the server TTFT when generation-duration is absent. The derived window
    # is after the first token, so it covers completion - 1 decode intervals.
    perf = perf_metrics.is_a?(Hash) ? perf_metrics : nil
    fw_ttft = perf && coerce_number(perf["server-time-to-first-token"])
    if server_ttft.nil? && fw_ttft && fw_ttft > 0
      server_ttft = fw_ttft.to_f.round(3)
    end

    if perf && server_tps.nil? && completion && completion > 1
      gen_dur = coerce_number(perf["generation-duration"])
      if gen_dur && gen_dur > 0
        if trusted_server_window?(completion, gen_dur)
          server_tps = (completion.to_f / gen_dur).round(1)
          server_tps_source = :fireworks
        end
      elsif completion >= MIN_ARRIVAL_TPS_TOKENS
        proc_time = coerce_number(perf["server-processing-time"])
        decode_dur = proc_time - fw_ttft if proc_time && fw_ttft && proc_time > fw_ttft
        if decode_dur && decode_dur >= MIN_TPS_DURATION
          server_tps = ((completion - 1).to_f / decode_dur).round(1)
          server_tps_source = :fireworks
        end
      end
    end

    # vLLM energy comment: server_duration is the total request time
    # (prefill + decode). With an arrival TTFT, short replies can arrive in a
    # few network writes, so their observed span misses decode time; hidden
    # reasoning that is only counted in usage has the same problem. Both use
    # completion / sd, which covers every completion token and can only come
    # out low. Otherwise derive a decode window: subtract a server-reported
    # TTFT directly, and for an arrival TTFT never shrink the window below the
    # token span actually observed (the arrival clock also includes connection
    # setup and round-trip time).
    if server_tps.nil? && completion && completion > 1
      sd = coerce_number(server_duration)
      if sd && sd > 0
        if server_ttft.nil? && (completion < MIN_ARRIVAL_TPS_TOKENS || (thinking.to_i > 0 && !thinking_streamed))
          if trusted_server_window?(completion, sd)
            server_tps = (completion.to_f / sd).round(1)
            server_tps_source = :energy
          end
        else
          arrival_ttft = coerce_number(ttft)
          arrival = coerce_number(arrival_window)
          decode_dur = if server_ttft
            sd - server_ttft
          elsif arrival_ttft
            [sd - arrival_ttft, arrival || 0].max
          end
          if decode_dur && decode_dur >= MIN_TPS_DURATION
            server_tps = ((completion - 1).to_f / decode_dur).round(1)
            server_tps_source = :energy
          end
        end
      end
    end

    {completion: completion, thinking: thinking, content: content, content_clamped: clamped,
     server_tps: server_tps, server_ttft: server_ttft, server_tps_source: server_tps_source}
  end

  # Decode throughput from token arrival timestamps. N tokens observed from
  # first to last span N - 1 inter-token intervals, so the rate is
  # (N - 1) / elapsed. One token has no decode interval, and spans below
  # MIN_TPS_DURATION are rejected as timing noise.
  def self.compute_tps(token_count, first_time, last_time)
    return nil unless token_count && token_count > 1 && first_time && last_time
    elapsed = last_time - first_time
    return nil unless elapsed >= MIN_TPS_DURATION
    ((token_count - 1).to_f / elapsed).round(1)
  end

  # Walks response.read_body, parsing each chunk and updating `tracker`
  # with thinking/content timestamps. Captures cr.usage, cr.perf_metrics, and
  # cr.server_duration as they appear (last-seen-wins). The caller-supplied
  # block receives (chunk, cr, now) per chunk and may write the chunk to a
  # client, accumulate it, or do nothing.
  #
  # When ttft_timeout is set and http is provided, a background timer thread
  # finishes the http connection after ttft_timeout seconds if no first token
  # (thinking or content) has arrived. This proactively breaks read_body out
  # of its blocking wait — the application-level check alone can only fire
  # when a chunk arrives, which never happens if the provider sends nothing.
  # The timer is cancelled as soon as first_token is set. Stale connections
  # still fail fast with EOFError because the timer only fires on genuinely
  # slow connections (socket alive, no data for ttft_timeout seconds).
  # Returns [usage, perf_metrics, server_duration] — any may be nil.
  def self.consume_stream(response, tracker:, ttft_timeout: nil, request_start: nil, http: nil)
    usage = nil
    perf_metrics = nil
    server_duration = nil

    ttft_timer = nil
    ttft_fired = false
    ttft_lock = Mutex.new

    if ttft_timeout && http
      ttft_timer = Thread.new do
        Thread.current.report_on_exception = false
        sleep(ttft_timeout)
        ttft_lock.synchronize { ttft_fired = true }
        http.finish
      rescue IOError
        # Thread killed or connection already closed — timer cancelled, no-op
      end
    end

    begin
      response.read_body do |chunk|
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        cr = parse_chunk(chunk)
        usage = cr.usage if cr.usage
        perf_metrics = cr.perf_metrics if cr.perf_metrics
        server_duration = cr.server_duration if cr.server_duration
        tracker.record_thinking(now) if cr.has_thinking
        tracker.record_content(now) if cr.has_content
        if tracker.first_token && ttft_timer
          ttft_timer.kill
          ttft_timer = nil
        end
        if ttft_timeout && tracker.first_token.nil? && request_start && (now - request_start) > ttft_timeout
          raise HTTPSupport::TTFTTimeoutError, "No first token within #{ttft_timeout}s"
        end
        yield(chunk, cr, now) if block_given?
      end
    rescue IOError # includes EOFError; raised when the ttft timer finishes the connection
      if ttft_lock.synchronize { ttft_fired } && tracker.first_token.nil?
        raise HTTPSupport::TTFTTimeoutError, "No first token within #{ttft_timeout}s"
      else
        raise
      end
    ensure
      ttft_timer&.kill
    end

    [usage, perf_metrics, server_duration]
  end

  def self.stream_response(http, request, request_start, on_chunk: nil)
    timers = TimerTracker.new
    usage_data = nil
    perf_metrics = nil
    server_duration = nil
    error = nil

    http.request(request) do |response|
      unless response.is_a?(Net::HTTPSuccess)
        error = "HTTP #{response.code}: #{HTTPSupport.read_capped_error_body(response)}"
        next
      end

      usage_data, perf_metrics, server_duration = consume_stream(response, tracker: timers) do |chunk, cr, now|
        on_chunk&.call(chunk, cr, now)
      end
    end

    if error
      {error: error}
    else
      {
        first_token_time: timers.first_token,
        first_thinking_time: timers.first_thinking,
        last_thinking_time: timers.last_thinking,
        first_content_time: timers.first_content,
        last_content_time: timers.last_content,
        last_any_token_time: timers.last_any_token,
        usage_data: usage_data,
        perf_metrics: perf_metrics,
        server_duration: server_duration,
        request_start: request_start
      }
    end
  end

  def build_stream_result(log_prefix, tracker, usage_data, perf_metrics: nil, server_duration: nil, request_start: nil)
    request_start ||= @request_start
    arrival_ttft = tracker.first_token ? (tracker.first_token - request_start).round(3) : nil
    arrival_window = (tracker.first_token && tracker.last_any_token) ? (tracker.last_any_token - tracker.first_token).round(3) : nil
    ttft = arrival_ttft

    if usage_data.is_a?(Hash)
      tokens = Streaming.extract_token_counts(usage_data, perf_metrics: perf_metrics, server_duration: server_duration, ttft: arrival_ttft, arrival_window: arrival_window, thinking_streamed: !tracker.first_thinking.nil?)
      if tokens[:content_clamped] && Streaming.note_negative_content_once(log_prefix)
        settings.logger.warn("#{log_prefix} provider reported reasoning_tokens (#{tokens[:thinking]}) > completion_tokens (#{tokens[:completion]}); clamping content to 0. This indicates a bug at the provider — please verify their usage accounting.")
      end
      content_tps = Streaming.compute_tps(tokens[:content], tracker.first_content, tracker.last_content)
      thinking_tps = Streaming.compute_tps(tokens[:thinking], tracker.first_thinking, tracker.last_thinking)
      # Prefer server-side generation timing (matches provider dashboards) when
      # the provider reports it; fall back to the arrival-window estimate.
      total_tps = if tokens[:server_tps]
        tokens[:server_tps]
      elsif tokens[:completion] && tokens[:completion] >= MIN_ARRIVAL_TPS_TOKENS
        # Reasoning tokens that were counted but never streamed leave no
        # total rate to measure: total_tps stays nil and record_metrics
        # scores content_tps instead.
        unless tokens[:thinking].to_i > 0 && tracker.first_thinking.nil?
          Streaming.compute_tps(tokens[:completion], tracker.first_token, tracker.last_any_token)
        end
      end
      # Same for TTFT: server-side (queue + prefill) over arrival TTFT.
      ttft = tokens[:server_ttft] || ttft

      log_parts = []
      log_parts << "content=#{tokens[:content]}" if tokens[:content]&.positive?
      log_parts << "thinking=#{tokens[:thinking]}" if tokens[:thinking]&.positive?
      log_parts << "ttft=#{ttft}s"
      log_parts << "content_tps=#{content_tps}" if content_tps&.positive?
      log_parts << "thinking_tps=#{thinking_tps}" if thinking_tps&.positive?
      log_parts << "total_tps=#{total_tps}" if total_tps&.positive?

      settings.logger.info("#{log_prefix} Success | #{log_parts.join(" ")}")
      {success: true, content_tokens: tokens[:content], thinking_tokens: tokens[:thinking], ttft: ttft, content_tps: content_tps, thinking_tps: thinking_tps, total_tps: total_tps, completion_tokens: tokens[:completion]}
    else
      settings.logger.info("#{log_prefix} Success | ttft=#{ttft}s (no usage data from provider)")
      {success: true, content_tokens: nil, thinking_tokens: nil, ttft: ttft, content_tps: nil, thinking_tps: nil, completion_tokens: nil}
    end
  end

  def streaming_error(message, detail: nil)
    "data: #{{error: {message: message, detail: detail}}.to_json}\n\n"
  end

  # Responses-API-shaped error event. Used by the stream-end error path
  # and the generic rescue in the /v1/responses route, so every error a
  # client can observe in Responses mode is a `response.failed` event —
  # never a chat-style `{"error": ...}` payload.
  def streaming_responses_error(message, detail: nil)
    payload = {"type" => "response.failed", "response" => {}, "error" => {"code" => "proxy_error", "message" => message}}
    payload["error"]["detail"] = detail if detail
    "data: #{payload.to_json}\n\n"
  end
end
