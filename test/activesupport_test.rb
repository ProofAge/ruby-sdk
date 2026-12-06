# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"

# ActiveSupport changes Object#to_json and adds Duration, so it is loaded in a child process:
# the rest of the suite runs without it, as a plain Ruby program would.
class ActiveSupportTest < Minitest::Test
  SCRIPT = <<~'RUBY'
    require "active_support"
    require "active_support/core_ext/object/json"
    require "active_support/core_ext/numeric/time"
    require "proofage"

    secret = "sk_test_unit_secret_0123456789"
    fail_with = ->(message) { warn(message); exit 1 }

    client = ProofAge::Client.new(api_key: "pk_test_unit_0123456789", secret_key: secret, adapter: ->(_r) { nil })
    fail_with.call("client.to_json shows the secret") if client.to_json.include?(secret)
    fail_with.call("client.as_json shows the secret") if client.as_json.to_s.include?(secret)
    fail_with.call("client.instance_values shows the secret") if client.instance_values.to_s.include?(secret)
    ProofAge.configure { |c| c.secret_key = secret }
    fail_with.call("configuration.to_json shows the secret") if ProofAge.configuration.to_json.include?(secret)

    # The body is generated with JSON.generate, never ActiveSupport's to_json: no HTML escaping.
    body = ProofAge::Signing.encode_json_body({s: "<a href='x'>&</a>"})
    fail_with.call("the body was HTML-escaped: #{body}") unless body == %({"s":"<a href='x'>&</a>"})

    # A Duration is a valid tolerance.
    tolerance = ProofAge::Webhook.resolve_tolerance(10.minutes)
    fail_with.call("10.minutes resolved to #{tolerance.inspect}") unless tolerance.to_f == 600.0
    now = 1_800_000_000
    sig = ProofAge::Webhook.sign("{}", secret_key: secret, timestamp: now - 500)
    ok = ProofAge::Webhook.verify_signature!(raw_body: "{}", signature: sig, timestamp: (now - 500).to_s, auth_client: "pk",
      api_key: "pk", secret_key: secret, tolerance: 10.minutes, now: now)
    fail_with.call("10.minutes tolerance refused a 500 s old delivery") unless ok
    puts "ok"
  RUBY

  def test_active_support_changes_nothing_that_matters
    lib = File.expand_path("../lib", __dir__)
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", SCRIPT)
    assert status.success?, "child failed:\n#{out}\n#{err}"
    assert_equal "ok", out.strip
  end
end
