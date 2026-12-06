# frozen_string_literal: true

# The Faraday adapter against the stand-in: every call, and a query value with a space, +, / and
# non-ASCII proven on the wire through the stand-in's log of raw request targets.
require_relative "lib/harness"
require "proofage"
require "proofage/adapters/faraday"
require "net/http"
require "faraday/net_http_persistent" if ENV["FARADAY_ADAPTER"] == "net_http_persistent"

VID = "0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b"
name = ENV.fetch("FARADAY_ADAPTER", "net_http").to_sym
options = (name == :net_http_persistent) ? {adapter_options: {pool_size: 4}} : {}
client = ProofAge::Client.new(adapter: ProofAge::Adapters::Faraday.new(adapter: name, **options))
Harness.note(:faraday_adapter, name)
Harness.note(:faraday, Faraday::VERSION)

uri = URI(ENV.fetch("PROOFAGE_BASE_URL"))
log = -> { JSON.parse(Net::HTTP.get(URI("#{uri}/__log"))) }
start = log.call.size

Harness.check("workspace and create") do
  marker = unique_marker("far")
  client.workspace.get.id == "ws_1" && client.verifications.create(external_id: marker).external_id == marker
end
Harness.check("a query with a space, +, / and non-ASCII") do
  client.verifications.list(external_id: "a b+c/é", status: %w[approved declined], cursor: "~-_.*'()!")
  entry = log.call[start..].find { |e| e["requestUri"].start_with?("/v1/verifications?") }
  entry["requestUri"] == "/v1/verifications?cursor=~-_.%2A%27%28%29%21&external_id=a%20b%2Bc%2F%C3%A9&status=approved%2Cdeclined" &&
    entry["verdict"] == "accepted"
end
Harness.check("multipart upload and a byte-exact download") do
  bytes = (0..255).to_a.pack("C*") * 4
  client.verifications.upload_media(VID, file: bytes, type: "selfie").nil? &&
    client.verifications.download_media(VID, "media-1").bytes == bytes.bytes
end
Harness.check("a streamed download") do
  chunks = []
  client.verifications.download_media(VID, "media-1") { |c| chunks << c }
  !chunks.empty? && chunks.join.bytesize == 1024
end
Harness.check("body-less POST, DELETE with a body, 204") do
  client.verifications.submit(VID).nil? && client.verifications.erase_personal_data(VID, reason_code: "other", reason: "é").erasure &&
    client.verifications.block_face(VID).nil? && client.webhook_subscriptions.delete("whs_1").nil?
end
Harness.check("an error answer is typed") do
  client.request(:get, "does-not-exist")
  false
rescue ProofAge::NotFoundError => e
  e.code == "NOT_FOUND"
end
Harness.check("nothing refused") { log.call[start..].none? { |e| !["accepted", "replayed request"].include?(e["verdict"]) } }
Harness.finish
