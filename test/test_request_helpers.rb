# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/config_store"
require_relative "../lib/request_helpers"
require "sinatra/base"
require "rack/mock"
require "stringio"

class RequestHelpersTestApp < Sinatra::Base
  helpers RequestHelpers
  # Mirrors the production app: host authorization is disabled so the proxy is
  # reachable under any hostname; the helper-level origin guard protects it.
  set :host_authorization, {permitted_hosts: []}

  before do
    begin_request!
    authorize_request!
  end

  post "/echo" do
    req = parse_request
    content_type :json
    {model: req[:model_name], body: req[:body], headers: req[:headers]}.to_json
  end

  get "/v1/models" do
    content_type :json
    {data: []}.to_json
  end

  get "/health" do
    content_type :json
    {status: "ok"}.to_json
  end

  get "/metrics" do
    metrics_token_required!
    content_type "text/plain"
    "ok"
  end

  get "/boom" do
    halt json_error(status: 418, message: "teapot", detail: "d", type: "test")
  end
end

class TestRequestHelpers < Minitest::Test
  def setup
    @orig_data = ConfigStore.instance_variable_get(:@data)
    configure
  end

  def teardown
    ConfigStore.instance_variable_set(:@data, @orig_data)
  end

  def configure(auth_token: nil, metrics_token: nil, max_body_size: 1024, allowed_hosts: [])
    ConfigStore.instance_variable_set(:@data, {
      models: {"m1" => {"name" => "m1"}},
      auth_token: auth_token,
      metrics_token: metrics_token,
      max_body_size: max_body_size,
      allowed_hosts: allowed_hosts
    })
  end

  def post_echo(body, headers = {})
    Rack::MockRequest.new(RequestHelpersTestApp).post(
      "/echo",
      {"CONTENT_TYPE" => "application/json", "HTTP_HOST" => "localhost", :input => body}.merge(headers)
    )
  end

  def get(path, headers = {})
    Rack::MockRequest.new(RequestHelpersTestApp).get(
      path, {"HTTP_HOST" => "localhost"}.merge(headers)
    )
  end

  # -- parse_request --------------------------------------------------

  def test_rejects_non_object_json_bodies
    ["[]", "\"string\"", "123", "null", "true"].each do |raw|
      res = post_echo(raw)
      assert_equal 400, res.status, "body #{raw} must be a 400"
      error = JSON.parse(res.body)["error"]
      assert_equal "invalid_request", error["type"]
      assert_includes error["message"], "JSON object"
    end
  end

  def test_rejects_invalid_json
    res = post_echo("{not json")
    assert_equal 400, res.status
    assert_equal "invalid_request", JSON.parse(res.body)["error"]["type"]
  end

  def test_rejects_missing_model
    res = post_echo("{}")
    assert_equal 400, res.status
    assert_includes JSON.parse(res.body)["error"]["message"], "model"
  end

  def test_rejects_unknown_model
    res = post_echo('{"model":"nope"}')
    assert_equal 404, res.status
    assert_equal "model_not_found", JSON.parse(res.body)["error"]["type"]
  end

  def test_passes_through_allowed_headers_only
    res = post_echo('{"model":"m1","stream":false}', {
      "HTTP_AUTHORIZATION" => "Bearer client-token",
      "HTTP_OPENAI_ORGANIZATION" => "org-1",
      "HTTP_X_OTHER" => "secret"
    })
    assert_equal 200, res.status
    payload = JSON.parse(res.body)
    assert_equal "m1", payload["model"]
    assert_equal({"Authorization" => "Bearer client-token", "OpenAI-Organization" => "org-1"}, payload["headers"])
  end

  def test_rejects_body_over_content_length_limit
    configure(max_body_size: 512)
    res = post_echo("x" * 2048)
    assert_equal 413, res.status
    assert_equal "request_too_large", JSON.parse(res.body)["error"]["type"]
  end

  # -- bearer auth ----------------------------------------------------

  def test_metrics_requires_configured_metrics_token
    configure(auth_token: "auth-token-0123456789", metrics_token: "metrics-token-0123456789")
    assert_equal 401, get("/metrics").status
    assert_equal 401, get("/metrics", {"HTTP_AUTHORIZATION" => "Bearer wrong"}).status
    assert_equal 401, get("/metrics", {"HTTP_AUTHORIZATION" => "Basic abc"}).status
    assert_equal 200, get("/metrics", {"HTTP_AUTHORIZATION" => "Bearer metrics-token-0123456789"}).status
  end

  def test_metrics_falls_back_to_main_auth_token
    configure(auth_token: "auth-token-0123456789")
    assert_equal 401, get("/metrics").status
    assert_equal 200, get("/metrics", {"HTTP_AUTHORIZATION" => "Bearer auth-token-0123456789"}).status
  end

  def test_metrics_is_open_when_no_tokens_configured
    configure
    assert_equal 200, get("/metrics").status
  end

  # -- origin and host guard ------------------------------------------

  def test_allows_requests_without_origin_header
    assert_equal 200, post_echo('{"model":"m1"}').status
  end

  def test_allows_same_host_origin
    res = post_echo('{"model":"m1"}', {"HTTP_HOST" => "localhost:9234", "HTTP_ORIGIN" => "http://localhost:3000"})
    assert_equal 200, res.status
  end

  def test_allows_uppercase_origin_host
    res = post_echo('{"model":"m1"}', {"HTTP_HOST" => "localhost:9234", "HTTP_ORIGIN" => "http://LOCALHOST:3000"})
    assert_equal 200, res.status
  end

  def test_rejects_cross_origin_browser_requests
    res = post_echo('{"model":"m1"}', {"HTTP_HOST" => "localhost:9234", "HTTP_ORIGIN" => "https://evil.example"})
    assert_equal 403, res.status
    assert_equal "forbidden", JSON.parse(res.body)["error"]["type"]
  end

  def test_rejects_null_origin
    res = post_echo('{"model":"m1"}', {"HTTP_HOST" => "localhost", "HTTP_ORIGIN" => "null"})
    assert_equal 403, res.status
  end

  def test_malformed_origin_returns_403_not_500
    res = post_echo('{"model":"m1"}', {"HTTP_HOST" => "localhost", "HTTP_ORIGIN" => "http://exa mple"})
    assert_equal 403, res.status
  end

  def test_rejects_dns_rebinding_post_with_matching_origin
    res = post_echo('{"model":"m1"}', {
      "HTTP_HOST" => "attacker.example:9234",
      "HTTP_ORIGIN" => "http://attacker.example:9234"
    })
    assert_equal 403, res.status
    assert_equal "forbidden", JSON.parse(res.body)["error"]["type"]
  end

  def test_rejects_dns_rebinding_get_without_origin
    res = get("/v1/models", {"HTTP_HOST" => "attacker.example"})
    assert_equal 403, res.status
  end

  def test_rejects_origin_compared_against_forwarded_host
    res = post_echo('{"model":"m1"}', {
      "HTTP_HOST" => "localhost:9234",
      "HTTP_ORIGIN" => "https://evil.example",
      "HTTP_X_FORWARDED_HOST" => "evil.example"
    })
    assert_equal 403, res.status
  end

  def test_allows_loopback_hosts
    ["localhost:9234", "127.0.0.1:9234", "[::1]:9234"].each do |host|
      res = get("/v1/models", {"HTTP_HOST" => host})
      assert_equal 200, res.status, "#{host} must be allowed"
    end
  end

  def test_allows_ipv6_same_host_origin
    res = post_echo('{"model":"m1"}', {
      "HTTP_HOST" => "[::1]:9234",
      "HTTP_ORIGIN" => "http://[::1]:3000"
    })
    assert_equal 200, res.status
  end

  def test_rejects_ipv6_cross_origin
    res = post_echo('{"model":"m1"}', {
      "HTTP_HOST" => "[::1]:9234",
      "HTTP_ORIGIN" => "http://[::2]:9234"
    })
    assert_equal 403, res.status
  end

  def test_allows_ip_literal_hosts
    ["192.168.1.50:9234", "8.8.8.8:9234"].each do |host|
      res = get("/v1/models", {"HTTP_HOST" => host})
      assert_equal 200, res.status, "#{host} is an IP literal and must be allowed"
    end
  end

  def test_allows_wildcard_localhost_subdomain
    assert_equal 200, get("/v1/models", {"HTTP_HOST" => "foo.localhost:9234"}).status
  end

  def test_rejects_localhost_suffix_spoofing
    res = get("/v1/models", {"HTTP_HOST" => "localhost.attacker.example"})
    assert_equal 403, res.status
  end

  def test_rejects_forwarded_host_spoofing_without_origin
    res = get("/v1/models", {
      "HTTP_HOST" => "attacker.example",
      "HTTP_X_FORWARDED_HOST" => "localhost"
    })
    assert_equal 403, res.status
  end

  def test_allows_configured_allowed_hosts
    configure(allowed_hosts: ["mybox.tailnet.ts.net"])
    assert_equal 200, get("/v1/models", {"HTTP_HOST" => "mybox.tailnet.ts.net:9234"}).status
    assert_equal 200, post_echo('{"model":"m1"}', {
      "HTTP_HOST" => "mybox.tailnet.ts.net:9234",
      "HTTP_ORIGIN" => "https://mybox.tailnet.ts.net"
    }).status
    assert_equal 403, post_echo('{"model":"m1"}', {
      "HTTP_HOST" => "mybox.tailnet.ts.net:9234",
      "HTTP_ORIGIN" => "https://evil.example"
    }).status
  end

  def test_allowed_hosts_requires_exact_match
    configure(allowed_hosts: ["mybox.tailnet.ts.net"])
    ["evilmybox.tailnet.ts.net", "other.example"].each do |host|
      assert_equal 403, get("/v1/models", {"HTTP_HOST" => host}).status, "#{host} must not match"
    end
  end

  # -- authorize_request! wiring --------------------------------------

  def test_authorize_requires_bearer_for_protected_paths
    configure(auth_token: "auth-token-0123456789")
    assert_equal 401, get("/v1/models").status
    assert_equal 401, get("/v1/models", {"HTTP_AUTHORIZATION" => "Bearer wrong"}).status
    assert_equal 200, get("/v1/models", {"HTTP_AUTHORIZATION" => "Bearer auth-token-0123456789"}).status
  end

  def test_authorize_leaves_health_public
    configure(auth_token: "auth-token-0123456789")
    assert_equal 200, get("/health").status
  end

  def test_authorize_metrics_uses_metrics_token_not_main_token
    configure(auth_token: "auth-token-0123456789", metrics_token: "metrics-token-0123456789")
    assert_equal 401, get("/metrics").status
    assert_equal 401, get("/metrics", {"HTTP_AUTHORIZATION" => "Bearer auth-token-0123456789"}).status
    assert_equal 200, get("/metrics", {"HTTP_AUTHORIZATION" => "Bearer metrics-token-0123456789"}).status
  end

  def test_every_response_carries_request_id_header
    res = get("/v1/models")
    assert_match(/\A[0-9a-f]{16}\z/, res.headers["X-Request-Id"])

    configure(auth_token: "auth-token-0123456789")
    res = get("/v1/models")
    assert_equal 401, res.status
    assert_match(/\A[0-9a-f]{16}\z/, res.headers["X-Request-Id"])

    configure
    res = post_echo('{"model":"m1"}', {"HTTP_ORIGIN" => "https://evil.example"})
    assert_equal 403, res.status
    assert_match(/\A[0-9a-f]{16}\z/, res.headers["X-Request-Id"])
  end

  # -- body limit helpers ---------------------------------------------

  def test_human_size_formats_whole_megabytes_without_decimal
    helper = Object.new.extend(RequestHelpers)
    assert_equal "10MB", helper.human_size(10 * 1024 * 1024)
    assert_equal "1MB", helper.human_size(1_048_575)
    assert_equal "2KB", helper.human_size(2048)
  end

  def test_reports_two_kilobyte_limit_readably
    configure(max_body_size: 2048)
    res = post_echo("x" * 4096)
    assert_equal 413, res.status
    assert_includes JSON.parse(res.body)["error"]["message"], "max 2KB"
  end

  def test_rejects_oversized_body_without_content_length
    configure(max_body_size: 1024)
    input = StringIO.new("x" * 4096)
    env = Rack::MockRequest.env_for("/echo", method: "POST", input: input)
    env.delete("CONTENT_LENGTH")
    env["CONTENT_TYPE"] = "application/json"
    env["HTTP_HOST"] = "localhost"
    status, = RequestHelpersTestApp.call(env)
    assert_equal 413, status
  end

  def test_empty_read_ends_body_loop
    configure(max_body_size: 1024)
    empty_then_boom = Object.new
    calls = 0
    empty_then_boom.define_singleton_method(:read) do |_len|
      calls += 1
      raise "read called after empty chunk" if calls > 1
      ""
    end
    env = Rack::MockRequest.env_for("/echo", method: "POST", input: empty_then_boom)
    env.delete("CONTENT_LENGTH")
    env["CONTENT_TYPE"] = "application/json"
    env["HTTP_HOST"] = "localhost"
    status, = RequestHelpersTestApp.call(env)
    assert_equal 400, status
    assert_equal 1, calls
  end

  # -- json_error -----------------------------------------------------

  def test_json_error_returns_status_and_structured_body
    res = get("/boom")
    assert_equal 418, res.status
    payload = JSON.parse(res.body)
    assert_equal({"message" => "teapot", "type" => "test", "detail" => "d"}, payload["error"])
  end
end
