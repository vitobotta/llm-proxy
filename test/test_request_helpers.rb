# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/config_store"
require_relative "../lib/request_helpers"
require "sinatra/base"
require "rack/mock"

class RequestHelpersTestApp < Sinatra::Base
  helpers RequestHelpers
  # Mirrors the production app: host authorization is disabled so the proxy is
  # reachable under any hostname; the helper-level origin guard protects it.
  set :host_authorization, {permitted_hosts: []}

  before do
    reject_cross_origin_browser_request!
  end

  post "/echo" do
    req = parse_request
    content_type :json
    {model: req[:model_name], body: req[:body], headers: req[:headers]}.to_json
  end

  get "/metrics-test" do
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

  def configure(auth_token: nil, metrics_token: nil, max_body_size: 1024)
    ConfigStore.instance_variable_set(:@data, {
      models: {"m1" => {"name" => "m1"}},
      auth_token: auth_token,
      metrics_token: metrics_token,
      max_body_size: max_body_size
    })
  end

  def post_echo(body, headers = {})
    Rack::MockRequest.new(RequestHelpersTestApp).post(
      "/echo",
      {"CONTENT_TYPE" => "application/json", :input => body}.merge(headers)
    )
  end

  def get(path, headers = {})
    Rack::MockRequest.new(RequestHelpersTestApp).get(path, headers)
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
    assert_equal 401, get("/metrics-test").status
    assert_equal 401, get("/metrics-test", {"HTTP_AUTHORIZATION" => "Bearer wrong"}).status
    assert_equal 401, get("/metrics-test", {"HTTP_AUTHORIZATION" => "Basic abc"}).status
    assert_equal 200, get("/metrics-test", {"HTTP_AUTHORIZATION" => "Bearer metrics-token-0123456789"}).status
  end

  def test_metrics_falls_back_to_main_auth_token
    configure(auth_token: "auth-token-0123456789")
    assert_equal 401, get("/metrics-test").status
    assert_equal 200, get("/metrics-test", {"HTTP_AUTHORIZATION" => "Bearer auth-token-0123456789"}).status
  end

  def test_metrics_is_open_when_no_tokens_configured
    configure
    assert_equal 200, get("/metrics-test").status
  end

  # -- origin guard ---------------------------------------------------

  def test_allows_requests_without_origin_header
    assert_equal 200, post_echo('{"model":"m1"}').status
  end

  def test_allows_same_host_origin
    res = post_echo('{"model":"m1"}', {"HTTP_HOST" => "example.org", "HTTP_ORIGIN" => "http://example.org:3000"})
    assert_equal 200, res.status
  end

  def test_rejects_cross_origin_browser_requests
    res = post_echo('{"model":"m1"}', {"HTTP_HOST" => "example.org", "HTTP_ORIGIN" => "https://evil.example"})
    assert_equal 403, res.status
    assert_equal "forbidden", JSON.parse(res.body)["error"]["type"]
  end

  def test_rejects_null_origin
    res = post_echo('{"model":"m1"}', {"HTTP_HOST" => "example.org", "HTTP_ORIGIN" => "null"})
    assert_equal 403, res.status
  end

  # -- json_error -----------------------------------------------------

  def test_json_error_returns_status_and_structured_body
    res = get("/boom")
    assert_equal 418, res.status
    payload = JSON.parse(res.body)
    assert_equal({"message" => "teapot", "type" => "test", "detail" => "d"}, payload["error"])
  end
end
