# frozen_string_literal: true

require "test_helper"
require "proofage/testing"

class ExpectedDetailsTest < Minitest::Test
  BLOCK = {
    "result" => "mismatch",
    "fields" => {
      "first_name" => {"result" => "match", "expected" => "Ada", "document" => "ADA"},
      "last_name" => {"result" => "mismatch", "expected" => "Smith", "document" => "LOVELACE"}
    }
  }.freeze

  def client_with(*answers)
    @adapter = FakeAdapter.new(*answers)
    build_client(@adapter)
  end

  def test_create_sends_expected_details
    client = client_with(response(201, {"id" => "v"}))
    expected = {first_name: "Ada", last_name: "Smith", date_of_birth: "1998-04-03"}

    client.verifications.create(expected_details: expected)

    assert_equal({"expected_details" => expected.transform_keys(&:to_s)}, JSON.parse(@adapter.requests.last.body))
  end

  def test_a_verification_carries_the_block_and_the_review_reason
    client = client_with(response(200, {"id" => "v", "status" => "review",
      "reason" => "expected_details.name.mismatch", "expected_details" => BLOCK}))

    verification = client.verifications.get("v")

    assert_equal ProofAge::ExpectedDetailsResult::MISMATCH, verification.expected_details.result
    assert_equal "LOVELACE", verification.expected_details.fields.last_name.document
    assert_nil verification.expected_details.fields.date_of_birth
    assert_equal ProofAge::ReasonOutcome::REVIEW, verification.reason_info.outcome
  end

  def test_a_webhook_carries_the_block
    signed = ProofAge::Testing.signed_webhook({"verification_id" => "v", "status" => "review",
      "expected_details" => BLOCK}, api_key: "key", secret_key: "secret")

    event = ProofAge::Webhook.verify!(signed.body, signed.headers, api_key: "key", secret_key: "secret")

    assert_equal "match", event.expected_details.fields.first_name.result
  end
end
