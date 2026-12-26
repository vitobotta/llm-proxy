# frozen_string_literal: true

require "json"
require "uri"
require "ipaddr"
require "securerandom"
require "rack/utils"

# Sinatra helpers shared by the data-plane and admin routes: JSON error
# formatting, request body parsing/validation, bearer-token auth, and the
# browser-origin guard for unauthenticated mode.
#
# Extracted from proxy.rb so the request-handling surface can be unit tested
# with a minimal Sinatra app instead of booting the full proxy (which starts
# background threads and pre-warms upstream connections).
module RequestHelpers
  ALLOWED_HEADERS = ["Authorization", "OpenAI-Organization", "OpenAI-Beta"].freeze
  BODY_CHUNK_SIZE = 64 * 1024

  def json_error(status:, message:, detail: nil, type: "proxy_error")
    content_type :json
    body = {error: {message: message, type: type}}
    body[:error][:detail] = detail if detail
    [status, body.to_json]
  end

  def human_size(bytes)
    if bytes >= 1024 * 1024
      mb = bytes / 1_048_576.0
      "#{(mb % 1).zero? ? mb.to_i : mb.round(1)}MB"
    else
      kb = [bytes / 1024.0, 1].max.round
      (kb >= 1024) ? "1MB" : "#{kb}KB"
    end
  end

  # Assigns the per-request id used in logs and the X-Request-Id response
  # header. Kept in a helper so the minimal test app exercises the same
  # wiring as the production before-hook.
  def begin_request!
    @request_id = SecureRandom.hex(8)
    @request_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @client_ip = request.ip
    Thread.current[:request_id] = @request_id
    headers["X-Request-Id"] = @request_id
  end

  # Single auth decision for the production before-hook and the test app:
  # bearer token when one is configured and the path requires it, otherwise
  # the host/origin guard for unauthenticated mode.
  def authorize_request!
    auth_token = ConfigStore.auth_token
    if auth_token && requires_auth?(request.path)
      require_bearer_token!(auth_token)
    elsif !auth_token
      reject_untrusted_browser_request!
    end
  end

  def parse_request(allowed_headers: ALLOWED_HEADERS)
    max_body_size = ConfigStore.max_body_size
    cl = request.env["CONTENT_LENGTH"]&.to_i
    if cl && cl > max_body_size
      halt json_error(status: 413, message: "Request body too large (max #{human_size(max_body_size)})", type: "request_too_large")
    end

    # Read the body in bounded chunks so a client can't OOM the proxy
    # by streaming a huge body past the size check.
    body_raw = +""
    while (chunk = request.body.read(BODY_CHUNK_SIZE))
      break if chunk.empty?
      body_raw << chunk
      if body_raw.bytesize > max_body_size
        halt json_error(status: 413, message: "Request body too large (max #{human_size(max_body_size)})", type: "request_too_large")
      end
    end
    body = JSON.parse(body_raw)
    unless body.is_a?(Hash)
      halt json_error(status: 400, message: "Request body must be a JSON object", type: "invalid_request")
    end

    model_name = body["model"]
    halt json_error(status: 400, message: "Missing 'model' in request body", type: "invalid_request") unless model_name

    model = ConfigStore.model(model_name)
    halt json_error(status: 404, message: "Model '#{model_name}' not found in configuration", type: "model_not_found") unless model

    incoming_headers = {}
    allowed_headers.each do |h|
      env_key = "HTTP_#{h.upcase.tr("-", "_")}"
      incoming_headers[h] = request.env[env_key] if request.env[env_key]
    end

    {body: body, model: model, model_name: model_name, headers: incoming_headers}
  rescue JSON::ParserError
    halt json_error(status: 400, message: "Invalid JSON body", type: "invalid_request")
  end

  def bearer_token_from_request
    auth_header = request.env["HTTP_AUTHORIZATION"].to_s
    return nil unless auth_header.start_with?("Bearer ")
    token = auth_header[7..]
    (token && !token.empty?) ? token : nil
  end

  def valid_bearer_token?(token, expected)
    return false unless token && !token.empty? && expected
    Rack::Utils.secure_compare(token, expected)
  end

  def require_bearer_token!(expected)
    token = bearer_token_from_request
    if token.nil?
      halt json_error(status: 401, message: "Unauthorized — expected Bearer token", type: "authentication_error")
    end
    unless valid_bearer_token?(token, expected)
      halt json_error(status: 401, message: "Unauthorized", type: "authentication_error")
    end
  end

  def requires_auth?(path)
    # /health is always public so load balancers can probe.
    # /metrics is gated by its own metrics_token_required! — if no
    # metrics_token is set, it falls through to the main auth.token.
    return false if path == "/health"
    return false if path == "/metrics" && ConfigStore.metrics_token
    true
  end

  def metrics_token_required!
    token = ConfigStore.metrics_token
    effective = token || ConfigStore.auth_token
    return unless effective
    require_bearer_token!(effective)
  end

  # Guard for unauthenticated (development) mode. Host authorization is
  # disabled so the proxy is reachable under any hostname; without this guard
  # any web page a user visits could send cross-origin requests to a local
  # proxy (DNS rebinding / simple cross-origin POST burning provider credits).
  # Non-browser clients send no Origin header and are unaffected.
  #
  # Two checks:
  # 1. The raw Host header must be a loopback name (`localhost`, `*.localhost`),
  #    an IP literal, or listed in `server.allowed_hosts` (Tailscale/custom
  #    DNS setups). This blocks DNS rebinding, where the browser sends a
  #    matching Origin and Host on the attacker's hostname.
  # 2. A browser Origin header, when present, must match the raw Host hostname
  #    (case-insensitively) — never `request.host`, which honours
  #    X-Forwarded-Host.
  def reject_untrusted_browser_request!
    hostname = request_hostname
    unless allowed_host?(hostname)
      halt json_error(status: 403, message: "Host not permitted", type: "forbidden")
    end

    origin = request.env["HTTP_ORIGIN"]
    return if origin.nil? || origin.empty?
    origin_host = begin
      URI.parse(origin).hostname
    rescue URI::InvalidURIError
      nil
    end
    return if origin_host && !origin_host.empty? && origin_host.casecmp?(hostname)
    halt json_error(status: 403, message: "Cross-origin browser requests are not allowed", type: "forbidden")
  end

  def request_hostname
    raw = request.env["HTTP_HOST"].to_s.strip
    return nil if raw.empty?
    if raw.start_with?("[")
      m = /\A\[([^\]]+)\](?::\d+)?\z/.match(raw)
      m && m[1].downcase
    else
      raw.sub(/:\d+\z/, "").downcase
    end
  end

  def allowed_host?(hostname)
    return false if hostname.nil? || hostname.empty?
    return true if hostname == "localhost" || hostname.end_with?(".localhost")
    return true if ip_literal?(hostname)
    allowed = (ConfigStore.respond_to?(:allowed_hosts) ? ConfigStore.allowed_hosts : nil) || []
    allowed.any? { |h| h.to_s.strip.downcase == hostname }
  end

  def ip_literal?(hostname)
    IPAddr.new(hostname)
    true
  rescue IPAddr::InvalidAddressError
    false
  end
end
