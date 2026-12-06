# frozen_string_literal: true

# "Never sent" classification on this runtime: a POST must be retried when the connection
# certainly never opened (refused, unresolvable name, black-holed address) and never when it may
# have been seen (a stalled TLS handshake, a 5xx).
require_relative "lib/harness"
require "proofage"
require "socket"
require "net/http"

class CountingAdapter
  attr_reader :calls, :errors

  def initialize
    @inner = ProofAge::HTTP::NetHTTPAdapter.new
    @calls = 0
    @errors = []
  end

  def call(request, &block)
    @calls += 1
    @inner.call(request, &block)
  rescue ProofAge::HTTP::Error => e
    @errors << e.class
    raise
  end
end

def client_for(base_url, adapter, **options)
  ProofAge::Client.new(base_url: base_url, adapter: adapter, retry_attempts: 3, retry_delay: 0.01, timeout: 1, **options)
end

VID = "0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b"
closed_port = TCPServer.new("127.0.0.1", 0).then { |s| s.addr[1].tap { s.close } }

{
  "connection refused" => "http://127.0.0.1:#{closed_port}",
  "unresolvable DNS name" => "http://proofage-no-such-host.invalid",
  "black-holed address (TCP connect timeout)" => "http://10.255.255.1",
  "black-holed address over https" => "https://10.255.255.1"
}.each do |label, base|
  adapter = CountingAdapter.new
  c = client_for(base, adapter)
  Harness.check("#{label}: a POST is retried on every attempt") do
    c.verifications.submit(VID)
    false
  rescue ProofAge::TransportError => e
    adapter.calls == 3 && adapter.errors.all? { |klass| klass == ProofAge::HTTP::ConnectError } && !e.is_a?(ProofAge::TimeoutError)
  end
end

# A TLS handshake that never answers may have been seen by the server: not "never sent".
stalled = TCPServer.new("127.0.0.1", 0)
Thread.new { loop { stalled.accept } }
adapter = CountingAdapter.new
Harness.check("a stalled TLS handshake is a timeout and a POST is not retried") do
  client_for("https://127.0.0.1:#{stalled.addr[1]}", adapter).verifications.submit(VID)
  false
rescue ProofAge::TimeoutError
  adapter.calls == 1 && adapter.errors == [ProofAge::HTTP::TimeoutError]
end
adapter = CountingAdapter.new
Harness.check("the same stalled handshake is retried for a GET") do
  client_for("https://127.0.0.1:#{stalled.addr[1]}", adapter).workspace.get
  false
rescue ProofAge::TimeoutError
  adapter.calls == 3
end

# Against the stand-in: a 5xx on a POST is returned at once, so the stand-in sees it once.
base = ENV.fetch("PROOFAGE_BASE_URL")
uri = URI(base)
control = lambda do |path, payload = nil|
  request = payload ? Net::HTTP::Post.new(path, "Content-Type" => "application/json") : Net::HTTP::Get.new(path)
  request.body = JSON.generate(payload) if payload
  Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }.body
end
before = JSON.parse(control.call("/__log")).size
control.call("/__inject", [{match: "POST /v1/verifications/#{VID}/blocked-face", status: 500, body: "{}"}])
adapter = CountingAdapter.new
Harness.check("a 5xx on a POST is not retried: the stand-in sees it once") do
  ProofAge::Client.new(adapter: adapter, retry_attempts: 3, retry_delay: 0.01).verifications.block_face(VID, reason_code: "other")
  false
rescue ProofAge::ServerError
  seen = JSON.parse(control.call("/__log"))[before..].count { |e| e["requestUri"].include?("blocked-face") }
  seen == 1 && adapter.calls == 1
end
Harness.finish
