# frozen_string_literal: true

require "test_helper"
require "pp"
require "yaml"

class ClientTest < Minitest::Test
  ENV_VARS = %w[
    PROOFAGE_API_KEY PROOFAGE_SECRET_KEY PROOFAGE_BASE_URL PROOFAGE_VERSION PROOFAGE_TIMEOUT
    PROOFAGE_RETRY_ATTEMPTS PROOFAGE_RETRY_DELAY PROOFAGE_WEBHOOK_TOLERANCE
  ].freeze

  def clean_env(extra = {}, &block)
    with_env(ENV_VARS.to_h { |name| [name, nil] }.merge(extra), &block)
  end

  def new_client(**options)
    clean_env { ProofAge::Client.new(api_key: API_KEY, secret_key: SECRET, adapter: FakeAdapter.new, **options) }
  end

  def captured_request(**options, &block)
    adapter = FakeAdapter.new(response(200, {"id" => "ws"}))
    clean_env do
      ProofAge::Client.new(api_key: API_KEY, secret_key: SECRET, adapter: adapter, **options).workspace.get
    end
    block&.call(adapter.requests.first)
    adapter.requests.first
  end

  # --- keys and environment --------------------------------------------------------------

  def test_keys_come_from_the_environment
    client = clean_env("PROOFAGE_API_KEY" => "pk_env", "PROOFAGE_SECRET_KEY" => "sk_env") { ProofAge::Client.new(adapter: FakeAdapter.new) }
    assert_includes client.inspect, "pk_env"
  end

  def test_a_missing_key_names_the_variable_to_set
    error = assert_raises(ProofAge::ConfigurationError) { clean_env { ProofAge::Client.new(secret_key: "s") } }
    assert_includes error.message, "PROOFAGE_API_KEY"
    error = assert_raises(ProofAge::ConfigurationError) { clean_env { ProofAge::Client.new(api_key: "p") } }
    assert_includes error.message, "PROOFAGE_SECRET_KEY"
  end

  def test_an_empty_string_counts_as_unset
    clean_env("PROOFAGE_API_KEY" => "pk_env", "PROOFAGE_SECRET_KEY" => "sk_env") do
      client = ProofAge::Client.new(api_key: "", secret_key: "", base_url: "", adapter: FakeAdapter.new)
      assert_includes client.inspect, "pk_env"
      assert_includes client.inspect, "https://api.proofage.net"
    end
    assert_raises(ProofAge::ConfigurationError) { clean_env("PROOFAGE_API_KEY" => "") { ProofAge::Client.new(secret_key: "s") } }
  end

  def test_the_default_base_url_and_version
    request = captured_request
    assert_equal "https://api.proofage.net/v1/workspace", request.url
  end

  def test_base_url_forms
    {
      "http://localhost:3000" => "http://localhost:3000/v1/workspace",
      "https://api.proofage.net/v1" => "https://api.proofage.net/v1/workspace",
      "https://api.proofage.net/v1/" => "https://api.proofage.net/v1/workspace",
      "https://api.proofage.net/" => "https://api.proofage.net/v1/workspace",
      "https://gw.example.com/proofage-proxy/v1" => "https://gw.example.com/proofage-proxy/v1/workspace",
      "https://gw.example.com/p" => "https://gw.example.com/p/v1/workspace",
      "https://API.example.com:443" => "https://API.example.com/v1/workspace",
      "http://[::1]:8080" => "http://[::1]:8080/v1/workspace"
    }.each do |base, url|
      assert_equal url, captured_request(base_url: base).url, base
    end
  end

  def test_the_signature_covers_the_versioned_path_only_not_the_proxy_prefix
    request = captured_request(base_url: "https://gw.example.com/proofage-proxy")
    canonical = "#{request.headers["X-Timestamp"]}.GET/v1/workspace"
    assert_equal OpenSSL::HMAC.hexdigest("SHA256", SECRET, canonical), request.headers["X-HMAC-Signature"]
  end

  def test_a_custom_version_changes_the_path_and_the_signature
    request = captured_request(version: "v2")
    assert_equal "https://api.proofage.net/v2/workspace", request.url
    canonical = "#{request.headers["X-Timestamp"]}.GET/v2/workspace"
    assert_equal OpenSSL::HMAC.hexdigest("SHA256", SECRET, canonical), request.headers["X-HMAC-Signature"]
  end

  def test_bad_settings_raise_configuration_errors
    [
      {base_url: "api.proofage.net"}, {base_url: "ftp://x"}, {base_url: "https://x?a=1"}, {base_url: "https://x?"},
      {base_url: "https://x#f"}, {base_url: "https://user:pw@x"}, {base_url: "https://"}, {base_url: "not a url"},
      {base_url: "https://é.example"},
      {version: ".."}, {version: "v 1"}, {version: "v1/x"}, {version: "%2e%2e"},
      {sdk_tokens: ["noslash"]}, {sdk_tokens: ["a b/1"]}, {sdk_tokens: ["a/b/c"]}, {sdk_tokens: ["/1"]}, {sdk_tokens: ["a/"]},
      {sdk_tokens: [nil]}, {user_agent: "tab\there"}, {user_agent: "é"}, {user_agent: "new\nline"},
      {timeout: 0}, {timeout: -1}, {timeout: "30"}, {timeout: Float::NAN}, {timeout: Float::INFINITY},
      {retry_attempts: 0}, {retry_attempts: -1}, {retry_attempts: 1.5}, {retry_delay: -1}, {retry_delay: "1"}
    ].each do |options|
      assert_raises(ProofAge::ConfigurationError, options.inspect) { new_client(**options) }
    end
  end

  def test_good_edge_settings
    assert new_client(retry_delay: 0)
    assert new_client(retry_attempts: 1, timeout: 0.5, retry_delay: 0.25)
  end

  def test_environment_numbers_use_the_php_units_seconds_and_milliseconds
    adapter = FakeAdapter.new(response(500, {}), response(200, {"id" => "w"}))
    sleeps = []
    env = {"PROOFAGE_TIMEOUT" => "7", "PROOFAGE_RETRY_DELAY" => "250", "PROOFAGE_RETRY_ATTEMPTS" => "2"}
    clean_env(env) do
      client = ProofAge::Client.new(api_key: "a", secret_key: "s", adapter: adapter, sleeper: ->(s) { sleeps << s })
      client.workspace.get
    end
    assert_equal [0.25], sleeps
    assert_equal 7.0, adapter.requests.first.read_timeout
    assert_equal 2, adapter.requests.size
  end

  def test_keywords_win_over_the_environment_and_are_seconds
    adapter = FakeAdapter.new(response(500, {}), response(200, {"id" => "w"}))
    sleeps = []
    clean_env("PROOFAGE_RETRY_DELAY" => "9999", "PROOFAGE_TIMEOUT" => "99") do
      ProofAge::Client.new(api_key: "a", secret_key: "s", adapter: adapter, retry_delay: 0.5, timeout: 3, sleeper: ->(s) { sleeps << s }).workspace.get
    end
    assert_equal [0.5], sleeps
    assert_equal 3.0, adapter.requests.first.read_timeout
  end

  def test_unparseable_environment_numbers_raise
    {
      "PROOFAGE_TIMEOUT" => ["abc", "0", "-3", "1.5"], "PROOFAGE_RETRY_ATTEMPTS" => ["x", "0", "-1"], "PROOFAGE_RETRY_DELAY" => ["x", "-5", "1.5"]
    }.each do |name, values|
      values.each do |value|
        error = assert_raises(ProofAge::ConfigurationError, "#{name}=#{value}") { new_client_with_env(name => value) }
        assert_includes error.message, name
      end
    end
    assert new_client_with_env("PROOFAGE_RETRY_DELAY" => "0")
  end

  def new_client_with_env(env)
    clean_env(env) { ProofAge::Client.new(api_key: "a", secret_key: "s", adapter: FakeAdapter.new) }
  end

  def test_base_url_and_version_come_from_the_environment
    clean_env("PROOFAGE_BASE_URL" => "https://gw.example.com/x/v1", "PROOFAGE_VERSION" => "v1") do
      adapter = FakeAdapter.new(response(200, {"id" => "w"}))
      ProofAge::Client.new(api_key: "a", secret_key: "s", adapter: adapter).workspace.get
      assert_equal "https://gw.example.com/x/v1/workspace", adapter.requests.first.url
    end
  end

  # --- identification --------------------------------------------------------------------

  def test_sdk_tokens_outermost_first_then_ruby_and_own_token_is_dropped
    assert_equal "ruby/#{ProofAge::VERSION}", captured_request.headers["X-ProofAge-Sdk"]
    request = captured_request(sdk_tokens: ["laravel-client/2.0.0", "Ruby/0.0.1", "wrapper/1"])
    assert_equal "laravel-client/2.0.0 wrapper/1 ruby/#{ProofAge::VERSION}", request.headers["X-ProofAge-Sdk"]
  end

  def test_default_user_agent_values_are_reduced_to_safe_characters
    assert_equal "a1.2", ProofAge::Identification.clean("a 1.2 é")
    assert_equal 32, ProofAge::Identification.clean("x" * 80).length
    assert_equal "ProofAge-Ruby/#{ProofAge::VERSION} (Ruby #{RUBY_VERSION}; #{RUBY_ENGINE})", ProofAge::Identification.default_user_agent
  end

  # --- secrecy ---------------------------------------------------------------------------

  def test_the_secret_is_in_no_instance_variable_and_no_representation
    client = new_client
    objects = [client, client.workspace, client.verifications, client.webhook_subscriptions]
    objects.each do |object|
      refute_includes ivar_dump(object), SECRET
      refute_includes object.inspect, SECRET
      refute_includes object.to_s, SECRET
      refute_includes PP.pp(object, +""), SECRET
    end
    refute_includes client.to_yaml, SECRET
    assert_raises(TypeError) { Marshal.dump(client) }
    assert_includes client.inspect, API_KEY[0, 8]
    refute_includes client.inspect, API_KEY
  end

  def ivar_dump(object, seen = {}.compare_by_identity)
    return "" if seen[object]
    seen[object] = true
    out = +""
    object.instance_variables.each do |name|
      value = object.instance_variable_get(name)
      out << name.to_s << "=" << value.to_s
      out << ivar_dump(value, seen) if value.is_a?(Object) && !value.is_a?(String) && !value.is_a?(Numeric) && !value.is_a?(Symbol) && !value.nil? && !value.is_a?(Module)
    end
    out
  end

  def test_the_secret_is_in_no_exception_message
    adapter = FakeAdapter.new(response(401, {"error" => {"code" => "INVALID_SIGNATURE", "message" => "bad"}}),
      ProofAge::HTTP::ConnectError.new("refused"), response(200, "<html>"))
    client = new_client_with(adapter)
    errors = []
    [-> { client.workspace.get }, -> { client.workspace.get }, -> { client.workspace.get }].each do |call|
      call.call
    rescue ProofAge::Error => e
      errors << e
    end
    assert_equal 3, errors.size
    errors.each do |error|
      refute_includes error.message, SECRET
      refute_includes error.full_message, SECRET
      refute_includes error.inspect, SECRET
    end
  end

  def new_client_with(adapter)
    clean_env { ProofAge::Client.new(api_key: API_KEY, secret_key: SECRET, adapter: adapter, retry_attempts: 1) }
  end

  def test_the_global_configuration_keeps_the_secret_behind_a_closure_too
    ProofAge.configure do |c|
      c.api_key = API_KEY
      c.secret_key = SECRET
    end
    configuration = ProofAge.configuration
    refute_includes ivar_dump(configuration), SECRET
    refute_includes configuration.inspect, SECRET
    refute_includes PP.pp(configuration, +""), SECRET
    refute_includes configuration.to_yaml, SECRET
    assert_includes configuration.inspect, "secret_key=***"
    assert_raises(TypeError) { Marshal.dump(configuration) }
    assert_equal :undefined, (configuration.respond_to?(:secret_key) ? configuration.secret_key : :undefined)
  end

  # --- global configuration --------------------------------------------------------------

  def test_configure_builds_one_shared_client_and_drops_it_on_reconfigure
    adapter = FakeAdapter.new(response(200, {"id" => "w"}))
    ProofAge.configure do |c|
      c.api_key = API_KEY
      c.secret_key = SECRET
      c.adapter = adapter
    end
    first = ProofAge.client
    assert_same first, ProofAge.client
    assert_equal "w", first.workspace.get.id
    assert_equal OpenSSL::HMAC.hexdigest("SHA256", SECRET, "#{adapter.requests.first.headers["X-Timestamp"]}.GET/v1/workspace"),
      adapter.requests.first.headers["X-HMAC-Signature"]
    ProofAge.configure { |c| c.base_url = "https://gw.example.com" }
    refute_same first, ProofAge.client
  end

  def test_the_global_client_is_built_once_under_contention
    ProofAge.configure do |c|
      c.api_key = API_KEY
      c.secret_key = SECRET
    end
    clients = Array.new(20) { Thread.new { ProofAge.client } }.map(&:value)
    assert_equal 1, clients.map(&:object_id).uniq.size
  end

  def test_reset_forgets_the_configuration
    ProofAge.configure { |c| c.api_key = API_KEY }
    ProofAge.reset!
    assert_nil ProofAge.configuration.api_key
  end

  def test_configure_can_read_the_configuration_inside_the_block
    ProofAge.configure { |c| c.api_key = ProofAge.configuration.api_key || "pk_x" }
    assert_equal "pk_x", ProofAge.configuration.api_key
  end

  # --- close -----------------------------------------------------------------------------

  def test_close_closes_only_an_adapter_the_client_owns
    supplied = Class.new do
      attr_reader :closed
      def call(*) = nil
      def close = (@closed = true)
    end.new
    ProofAge::Client.new(api_key: "a", secret_key: "s", adapter: supplied).close
    refute supplied.closed
    owned = ProofAge::Client.new(api_key: "a", secret_key: "s")
    assert_nil owned.close
  end

  # --- Client#request query keys -----------------------------------------------------------------

  def test_request_refuses_query_keys_the_server_would_normalise_differently
    c = new_client
    ["10", "9", 5, "a.b", "a b", "a[]", "a[b]", "a]", "é.x"].each do |key|
      error = assert_raises(ArgumentError, key.inspect) { c.request(:get, "verifications", query: {key => "1"}) }
      assert_includes error.message, "normalised"
    end
    adapter = FakeAdapter.new(response(200, {"ok" => true}))
    ok = clean_env { ProofAge::Client.new(api_key: "a", secret_key: "s", adapter: adapter) }
    assert_equal({"ok" => true}, ok.request(:get, "verifications", query: {"a_b" => "1", "b-c" => "2", :status => "x", "n1" => "3"}))
    assert_equal "https://api.proofage.net/v1/verifications?a_b=1&b-c=2&n1=3&status=x", adapter.requests.first.url
  end

  def test_a_400_is_a_bad_request_error
    assert_equal ProofAge::BadRequestError, ProofAge::APIError.class_for(400)
    assert_operator ProofAge::BadRequestError, :<, ProofAge::APIError
    error = ProofAge::APIError.from_response(
      http_method: "POST", path: "/v1/verifications", status: 400,
      body: '{"error":{"code":"IDEMPOTENCY_KEY_INVALID","message":"bad key"}}'
    )
    assert_instance_of ProofAge::BadRequestError, error
    assert_equal "IDEMPOTENCY_KEY_INVALID", error.code
    assert_equal 400, error.status
  end

  def test_the_global_configuration_passes_the_cap
    ProofAge.configure do |c|
      c.api_key = "pk"
      c.secret_key = "sk"
      c.retry_after_cap = 5
      c.adapter = FakeAdapter.new(response(429, {"error" => {"code" => "RATE_LIMIT"}}, "retry-after" => "10"))
    end
    error = assert_raises(ProofAge::RateLimitError) { ProofAge.client.workspace.get }
    assert_equal 10.0, error.retry_after
    assert_equal 1, ProofAge.configuration.adapter.requests.size
  end
end
