# frozen_string_literal: true

require "json"
require "securerandom"
require_relative "../proofage"

module ProofAge
  # Helpers for testing your own code; loaded only by +require "proofage/testing"+, never by
  # +require "proofage"+.
  module Testing
    # A webhook request ready to be sent to a receiver under test.
    #
    # @!attribute [r] body
    #   @return [String] the raw body (binary); the signature covers exactly these bytes
    # @!attribute [r] headers
    #   @return [Hash{String => String}] X-HMAC-Signature, X-Timestamp, X-Auth-Client and
    #     X-ProofAge-Webhook-Delivery-Id
    SignedWebhook = Data.define(:body, :headers)

    module_function

    # Builds a signed webhook as ProofAge sends it, so you can test a handler without ProofAge.
    #
    #   hook = ProofAge::Testing.signed_webhook(
    #     {"verification_id" => "v-1", "event" => "status.updated", "status" => "approved"},
    #     api_key: "pk_test_x", secret_key: "sk_test_x"
    #   )
    #   post "/webhooks/proofage", hook.body, hook.headers
    #
    # @param payload [Hash] the webhook payload
    # @param api_key [String] sent as +X-Auth-Client+
    # @param secret_key [String] signs the body
    # @param timestamp [Integer, nil] the signing time in Unix seconds; default now
    # @param delivery_id [String, nil] default a new UUID
    # @return [SignedWebhook]
    # @raise [ArgumentError] for an empty key
    def signed_webhook(payload, api_key:, secret_key:, timestamp: nil, delivery_id: nil)
      raise ArgumentError, "api_key must not be empty" if api_key.to_s.empty?
      raise ArgumentError, "secret_key must not be empty" if secret_key.to_s.empty?
      body = JSON.generate(payload).b
      time = timestamp || Time.now.to_i
      headers = {
        Webhook::HEADER_SIGNATURE => Webhook.sign(body, secret_key: secret_key, timestamp: time),
        Webhook::HEADER_TIMESTAMP => time.to_s,
        Webhook::HEADER_AUTH_CLIENT => api_key.to_s,
        Webhook::HEADER_DELIVERY_ID => delivery_id || SecureRandom.uuid
      }
      SignedWebhook.new(body: body, headers: headers)
    end
  end
end
