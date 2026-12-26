# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"
require "tmpdir"

class TestBoot < Minitest::Test
  def base_config(token: "0123456789abcdef0123456789abcdef")
    {
      "providers" => {
        "local" => {"base_url" => "http://127.0.0.1:9/v1", "api_key" => "test-key"}
      },
      "models" => [
        {"name" => "test-model", "providers" => [{"provider" => "local", "model" => "test-model", "primary" => true}]}
      ],
      "auth" => {"token" => token},
      "logging" => {"level" => "error"},
      "metrics" => {"tps_log" => {"interval" => 0}},
      "performance" => {"prewarm_connections" => false, "probing_enabled" => false, "config_poll_interval" => 0}
    }
  end

  def run_proxy(config, rack_env: "production")
    Dir.mktmpdir("llm_proxy_boot_") do |dir|
      config_path = File.join(dir, "config.yaml")
      state_dir = File.join(dir, "state")
      File.write(config_path, YAML.dump(config))
      env = {
        "CONFIG_FILE" => config_path,
        "STATE_DIR" => state_dir,
        "RACK_ENV" => rack_env
      }
      stdout, stderr, status = Open3.capture3(
        env, RbConfig.ruby, "-I.", "-e", 'require "./proxy"',
        chdir: File.expand_path("..", __dir__)
      )
      return [stdout + stderr, status.exitstatus]
    end
  end

  def test_scalar_logging_reports_validator_error
    config = base_config.merge("logging" => 3)
    output, status = run_proxy(config)

    assert_equal 1, status, output
    assert_includes output, "'logging' must be a mapping"
  end

  def test_production_refuses_placeholder_token
    config = base_config(token: "change-me-generate-a-random-token")
    output, status = run_proxy(config)

    assert_equal 78, status, output
    assert_match(/placeholder or too short/, output)
  end

  def test_production_accepts_strong_token
    output, status = run_proxy(base_config(token: "0123456789abcdef0123456789abcdef"))

    assert_equal 0, status, output
  end
end
