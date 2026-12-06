# frozen_string_literal: true

require "json"

# Signs webhook deliveries for the framework scenarios.
module Signed
  API_KEY = "pk_test_runtime_frameworks"
  SECRET = "sk_test_runtime_frameworks"
  BODY = JSON.generate("verification_id" => "0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b", "status" => "approved",
    "external_id" => "order-42", "timestamp" => "2026-12-06T10:00:00+00:00")

  module_function

  # Rack env headers of a delivery signed now, or forged (a bad signature).
  def headers(forged: false, body: BODY)
    ts = Time.now.to_i
    sig = forged ? ("0" * 64) : ProofAge::Webhook.sign(body, secret_key: SECRET, timestamp: ts)
    {"HTTP_X_HMAC_SIGNATURE" => sig, "HTTP_X_TIMESTAMP" => ts.to_s, "HTTP_X_AUTH_CLIENT" => API_KEY,
     "HTTP_X_PROOFAGE_WEBHOOK_DELIVERY_ID" => "d-1", "CONTENT_TYPE" => "application/json"}
  end

  # The same as real HTTP header names.
  def http_headers(forged: false, body: BODY)
    h = headers(forged: forged, body: body)
    {"X-HMAC-Signature" => h["HTTP_X_HMAC_SIGNATURE"], "X-Timestamp" => h["HTTP_X_TIMESTAMP"], "X-Auth-Client" => h["HTTP_X_AUTH_CLIENT"],
     "X-ProofAge-Webhook-Delivery-Id" => "d-1", "Content-Type" => "application/json"}
  end

  def configure!
    ProofAge.configure do |c|
      c.api_key = API_KEY
      c.secret_key = SECRET
    end
  end
end
