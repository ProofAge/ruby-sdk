# frozen_string_literal: true

# The scenario every runtime target runs against the stand-in API, with the gem installed from
# the built .gem file (never from the source tree). It prints one JSON line.
#
#   PROOFAGE_BASE_URL  the stand-in (or its TLS front)     PROOFAGE_API_KEY / PROOFAGE_SECRET_KEY
#   SCENARIO_TARGET    the label printed in the result
#   VECTORS            path of hmac-vectors.json (default: ../test/sdk-standard/fixtures next to this file)
require_relative "lib/harness"
require "proofage"
require "tmpdir"
require "pathname"

VID = "0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b"
BYTES = (0..255).to_a.pack("C*") * 8
include Harness # standard:disable Style/MixinUsage

client = ProofAge::Client.new # keys and base URL from the environment
Harness.note(:secure_compare, ProofAge::Webhook.secure_compare_backend)
Harness.note(:adapter, client.instance_variable_get(:@adapter).class.name)

# --- golden vectors ------------------------------------------------------------------------
vectors_path = ENV["VECTORS"] || File.expand_path("../test/sdk-standard/fixtures/hmac-vectors.json", __dir__)
if File.file?(vectors_path)
  vectors = JSON.parse(File.read(vectors_path))
  Harness.check("json vectors") do
    vectors["json"].all? do |v|
      query = v["query"] ? ProofAge::Signing.query_string(URI.decode_www_form(v["query"]).to_h) : ""
      canonical = ProofAge::Signing.canonical_json(v["method"], v["path"], query, v["body"], "")
      canonical.b == v["canonical"].b && ProofAge::Signing.hmac_hex(vectors["secret"], canonical) == v["expected"]
    end
  end
  Harness.check("multipart vectors") do
    vectors["multipart"].all? do |v|
      hashes = v["files"].map { |f| ProofAge::Signing.sha256_hex(f["content_base64"].unpack1("m")) }
      canonical = ProofAge::Signing.canonical_multipart(v["method"], v["path"], "", v["fields"], hashes, "")
      ProofAge::Signing.hmac_hex(vectors["secret"], canonical) == v["expected"]
    end
  end
  Harness.check("webhook vectors") do
    vectors["webhook"].all? { |v| ProofAge::Webhook.sign(v["payload"], secret_key: vectors["secret"], timestamp: v["timestamp"]) == v["expected"] }
  end
else
  Harness.note(:vectors, "skipped: #{vectors_path} not found")
end

# --- the API ------------------------------------------------------------------------------
Harness.check("workspace") { client.workspace.get.id == "ws_1" }
Harness.check("consent") { client.workspace.consent.id == 3 }
marker = unique_marker("scn")
created = nil
Harness.check("create") do
  created = client.verifications.create(external_id: marker, external_metadata: {"note" => "é/<&>"})
  created.external_id == marker && created.url.start_with?("https://idv.proofage.net/") && created.created_at.is_a?(Time)
end
Harness.check("list with a query") do
  page = client.verifications.list(status: %w[approved declined], external_id: "a b+c/é", limit: 5)
  page.next_cursor == "cursor-2" && page.data.first.external_metadata == []
end
Harness.check("get") { client.verifications.get(VID).status == "approved" }
Harness.check("accept consent") { client.verifications.accept_consent(VID, consent_version_id: 3, text_sha256: "ab" * 32).consent_version_id == 3 }
Harness.check("multipart upload") do
  client.verifications.upload_media(VID, file: BYTES, type: "document", side: "front", document: "passport", filename: "ünï.jpg").nil?
end
Harness.check("submit") { client.verifications.submit(VID).nil? }
Harness.check("document") { client.verifications.document(VID).document.fields.first_name == "Erika" }
Harness.check("download is byte-exact") do
  data = client.verifications.download_media(VID, "media-1")
  data.bytes == BYTES.bytes && data.encoding == Encoding::BINARY
end
Harness.check("download streams to a block") do
  chunks = []
  client.verifications.download_media(VID, "media-1") { |chunk| chunks << chunk }
  chunks.join.bytes == BYTES.bytes
end
Harness.check("download_media_to is atomic") do
  Dir.mktmpdir("proofage-scn") do |dir|
    path = File.join(dir, "front.bin")
    client.verifications.download_media_to(VID, "media-1", path)
    File.binread(path).bytes == BYTES.bytes && Dir.children(dir) == ["front.bin"]
  end
end
Harness.check("estimation, block face, erase, test outcome") do
  client.verifications.estimation(VID).age_threshold.passed == true &&
    client.verifications.block_face(VID, reason_code: "underage").nil? &&
    client.verifications.erase_personal_data(VID, reason_code: "test_data").erasure.reason == "test_data" &&
    client.verifications.set_test_outcome(VID, status: "approved").status == "approved"
end
Harness.check("subscriptions") do
  client.webhook_subscriptions.create(url: "https://example.com/h").id == "whs_1" &&
    client.webhook_subscriptions.list.data.size == 1 && client.webhook_subscriptions.delete("whs_1").nil?
end
Harness.check("Client#request") { client.request(:get, "verifications", query: {"x" => "a b"})["data"].is_a?(Array) }

# --- one deliberate refusal: a wrong secret ------------------------------------------------------
wrong = ProofAge::Client.new(secret_key: "sk_deliberately_wrong")
Harness.expect_raises("wrong secret is refused", ProofAge::AuthenticationError) { wrong.workspace.get }

# --- webhooks -------------------------------------------------------------------------------------
api_key = ENV.fetch("PROOFAGE_API_KEY")
secret = ENV.fetch("PROOFAGE_SECRET_KEY")
body = JSON.generate("verification_id" => VID, "status" => "approved", "timestamp" => "2026-12-06T10:00:00+00:00")
now = Time.now.to_i
sig = ProofAge::Webhook.sign(body, secret_key: secret, timestamp: now)
verify = lambda do |raw, signature = sig, timestamp = now|
  ProofAge::Webhook.verify_signature!(raw_body: raw, signature: signature, timestamp: timestamp.to_s, auth_client: api_key)
end
Harness.check("webhook verifies") { verify.call(body) == true }
Harness.expect_raises("a tampered webhook is refused", ProofAge::WebhookVerificationError) { verify.call(body.sub("approved", "declined")) }
Harness.check("an old webhook is refused") do
  old = ProofAge::Webhook.sign(body, secret_key: secret, timestamp: now - 400)
  verify.call(body, old, now - 400)
  false
rescue ProofAge::WebhookVerificationError => e
  e.code == "TIMESTAMP_TOO_OLD"
end
Harness.expect_raises("a re-encoded webhook is refused", ProofAge::WebhookVerificationError) { verify.call(JSON.pretty_generate(JSON.parse(body))) }

env = lambda do |raw, signature|
  {
    "REQUEST_METHOD" => "POST", "PATH_INFO" => "/hook", "SCRIPT_NAME" => "", "QUERY_STRING" => "", "SERVER_NAME" => "x", "SERVER_PORT" => "80",
    "rack.input" => StringIO.new(raw), "rack.errors" => $stderr, "CONTENT_LENGTH" => raw.bytesize.to_s,
    "HTTP_X_HMAC_SIGNATURE" => signature, "HTTP_X_TIMESTAMP" => now.to_s, "HTTP_X_AUTH_CLIENT" => api_key
  }
end
received = []
app = ProofAge::WebhookApp.new { |event| received << event.verification_id }
Harness.check("WebhookApp answers 200 and 401") do
  ok = app.call(env.call(body, sig))
  forged = app.call(env.call(body, "0" * 64))
  ok[0] == 200 && forged[0] == 401 && received == [VID]
end

Harness.finish
