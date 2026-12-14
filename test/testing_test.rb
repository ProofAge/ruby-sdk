# frozen_string_literal: true

require "test_helper"
require "proofage/testing"
require "open3"
require "rbconfig"

class TestingTest < Minitest::Test
  PK = "pk_test_helper"
  SK = "sk_test_helper_secret"

  def test_signed_webhook_signs_the_exact_body_it_returns
    payload = {"verification_id" => "v-1", "event" => "status.updated", "status" => "approved", "note" => "a/b caf\u00e9"}
    hook = ProofAge::Testing.signed_webhook(payload, api_key: PK, secret_key: SK, timestamp: 1_800_000_000, delivery_id: "d-1")
    assert_equal JSON.generate(payload).b, hook.body
    assert_equal Encoding::BINARY, hook.body.encoding
    assert_equal ProofAge::Webhook.sign(hook.body, secret_key: SK, timestamp: 1_800_000_000), hook.headers["X-HMAC-Signature"]
    assert_equal "1800000000", hook.headers["X-Timestamp"]
    assert_equal PK, hook.headers["X-Auth-Client"]
    assert_equal "d-1", hook.headers["X-ProofAge-Webhook-Delivery-Id"]
    event = ProofAge::Webhook.verify!(hook.body, hook.headers, api_key: PK, secret_key: SK, now: 1_800_000_000)
    assert_equal "d-1", event.delivery_id
    assert_equal "v-1", event.verification_id
  end

  def test_signed_webhook_defaults_the_time_and_the_delivery_id
    first = ProofAge::Testing.signed_webhook({"status" => "approved"}, api_key: PK, secret_key: SK)
    second = ProofAge::Testing.signed_webhook({"status" => "approved"}, api_key: PK, secret_key: SK)
    assert_in_delta Time.now.to_i, first.headers["X-Timestamp"].to_i, 5
    refute_empty first.headers["X-ProofAge-Webhook-Delivery-Id"]
    refute_equal first.headers["X-ProofAge-Webhook-Delivery-Id"], second.headers["X-ProofAge-Webhook-Delivery-Id"]
    assert ProofAge::Webhook.verify!(first.body, first.headers, api_key: PK, secret_key: SK)
  end

  def test_signed_webhook_refuses_an_empty_key
    [nil, ""].each do |bad|
      assert_raises(ArgumentError) { ProofAge::Testing.signed_webhook({"a" => 1}, api_key: bad, secret_key: SK) }
      assert_raises(ArgumentError) { ProofAge::Testing.signed_webhook({"a" => 1}, api_key: PK, secret_key: bad) }
    end
  end

  def test_requiring_proofage_does_not_load_the_testing_helper
    lib = File.expand_path("../lib", __dir__)
    out, status = without_bundler do
      Open3.capture2e(RbConfig.ruby, "-I", lib, "-e", 'require "proofage"; print defined?(ProofAge::Testing).inspect')
    end
    assert status.success?, out
    assert_equal "nil", out.strip
  end
end
