# frozen_string_literal: true

require "json"
require "uri"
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
      "#{(bytes / (1024.0 * 1024)).round(1)}MB"
    else
      "#{[bytes / 1024.0, 1].max.round}KB"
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
  # Non-browser clients send no Origin header and are unaffected; browser
  # requests are allowed when the Origin host matches the Host header host
  # (e.g. a same-host UI on another port).
  def reject_cross_origin_browser_request!
    origin = request.env["HTTP_ORIGIN"]
    return if origin.nil? || origin.empty?
    origin_host = begin
      URI.parse(origin).host
    rescue URI::InvalidURIError
      nil
    end
    return if origin_host && !origin_host.empty? && origin_host.casecmp?(request.host.to_s)
    halt json_error(status: 403, message: "Cross-origin browser requests are not allowed", type: "forbidden")
  end
end
