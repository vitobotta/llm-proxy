# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/config_store"
require_relative "../lib/request_helpers"
require_relative "../lib/request_handler"
require_relative "../lib/routes/completions"
require "sinatra/base"
require "rack/mock"

class EmbeddingsRouteTestApp < Sinatra::Base
  helpers RequestHelpers, RequestHandler
  set :host_authorization, {permitted_hosts: []}
  register Routes::Completions

  class << self
    attr_accessor :recorded_kwargs
  end

  def with_auto_select(model:, model_name:, path:, body:, headers:)
    yield({}, path, body, model_name, headers, "[test]", 60)
  end

  def try_single_request(provider_config, path, body, body_model, incoming_headers, **kwargs)
    self.class.recorded_kwargs = kwargs
    {success: true, response: [200, {}, ["{}"]]}
  end
end

class TestCompletionRoutes < Minitest::Test
  def setup
    @orig_data = ConfigStore.instance_variable_get(:@data)
    ConfigStore.instance_variable_set(:@data, {
      models: {"m1" => {"name" => "m1"}},
      max_body_size: 1024 * 1024
    })
    EmbeddingsRouteTestApp.recorded_kwargs = nil
  end

  def teardown
    ConfigStore.instance_variable_set(:@data, @orig_data)
  end

  def test_streaming_is_disabled_when_stream_is_omitted
    refute Routes::Completions.stream_requested?({})
  end

  def test_streaming_is_disabled_when_stream_is_false
    refute Routes::Completions.stream_requested?({"stream" => false})
  end

  def test_streaming_is_enabled_when_stream_is_true
    assert Routes::Completions.stream_requested?({"stream" => true})
  end

  def test_embeddings_route_passes_stream_nil_keyword
    res = Rack::MockRequest.new(EmbeddingsRouteTestApp).post(
      "/v1/embeddings",
      {"CONTENT_TYPE" => "application/json", :input => '{"model":"m1","input":"hi","stream":true}'}
    )

    assert_equal 200, res.status, res.body
    kwargs = EmbeddingsRouteTestApp.recorded_kwargs
    refute_nil kwargs
    assert kwargs.key?(:stream), "embeddings route must pass stream: nil explicitly"
    assert_nil kwargs[:stream]
  end
end
