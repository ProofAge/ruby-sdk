# frozen_string_literal: true

# Live check against a real TEST workspace (spec §9.6). Never part of CI or `rake test`.
#
#   bundle exec rake live            (reads PROOFAGE_API_KEY / PROOFAGE_SECRET_KEY from .env)
#
# It signs GET/POST/list calls, uploads a face-less image (a 422 with a code means the multipart
# signature was accepted), sets a test outcome, and receives one real webhook delivery: Puma
# serves ProofAge::WebhookApp on 127.0.0.1, a `cloudflared tunnel --url` quick tunnel makes it
# reachable, a subscription points at it, the delivery is verified and answered 200, and the
# subscription is deleted again. Keys are never printed.

$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)
require "proofage"
require "puma"
require "puma/server"
require "zlib"
require "net/http"
require "tmpdir"
require "json"

ROOT = File.expand_path("../..", __dir__)

def load_env
  path = File.join(ROOT, ".env")
  abort "no .env in #{ROOT}" unless File.exist?(path)
  File.foreach(path) do |line|
    key, value = line.strip.split("=", 2)
    ENV[key] = value if key&.start_with?("PROOFAGE_") && value && !value.empty?
  end
end

RESULTS = []

def check(name)
  detail = yield
  RESULTS << [true, name, detail]
  puts "PASS  #{name}#{" — #{detail}" if detail}"
rescue => e
  RESULTS << [false, name, "#{e.class}: #{e.message}"]
  puts "FAIL  #{name} — #{e.class}: #{e.message}"
end

# A 400×400 gradient PNG with no face, built with zlib only.
def gradient_png
  raw = (0...400).map { |y| "\x00".b + (0...400).map { |x| [x / 2, y / 2, 128].pack("C3") }.join }.join
  chunk = ->(type, data) { [data.bytesize].pack("N") + type + data + [Zlib.crc32(type + data)].pack("N") }
  "\x89PNG\r\n\x1A\n".b + chunk.call("IHDR", [400, 400, 8, 2, 0, 0, 0].pack("N2C5")) +
    chunk.call("IDAT", Zlib::Deflate.deflate(raw)) + chunk.call("IEND", "")
end

load_env
client = ProofAge::Client.new
puts "client: #{client.inspect}"

# The guard runs outside `check`, which would only record a failure and carry on: with a live
# workspace's keys the script must stop before it creates anything.
workspace = client.workspace.get
abort "refusing to run: #{workspace["name"].inspect} is not a test workspace (mode #{workspace["mode"].inspect})" unless workspace["mode"] == "test"
check("workspace.get") { "#{workspace["name"]} (#{workspace["mode"]})" }

consent = nil
check("workspace.consent") {
  consent = client.workspace.consent
  "version #{consent.version}"
}

external_id = "ruby-sdk-live-#{Time.now.to_i}"
created = nil
check("verifications.create (POST, Idempotency-Key)") do
  created = client.verifications.create(external_id: external_id, callback_url: "https://example.com/done",
    external_metadata: {"source" => "ruby-sdk live check", "ünïcode" => "✓"})
  raise "no url" unless created.url.to_s.start_with?("https://")
  "#{created.id} #{created.status}"
end

check("verifications.get") do
  v = client.verifications.get(created.id)
  raise "external_id #{v.external_id}" unless v.external_id == external_id
  raise "created_at is not a Time" unless v.created_at.is_a?(Time)
  "#{v.status}, created_at #{v.created_at.utc.iso8601}"
end

check("verifications.list with a query") do
  list = client.verifications.list(external_id: external_id, status: %w[created started], limit: 5)
  ids = list.data.map(&:id)
  raise "not found in #{ids}" unless ids.include?(created.id)
  "#{ids.size} item(s)"
end

check("verifications.accept_consent") do
  r = client.verifications.accept_consent(created.id, consent_version_id: consent.id, text_sha256: consent.text_sha256)
  r.to_h.keys.join(",")
end

check("verifications.upload_media (multipart) is signed correctly") do
  client.verifications.upload_media(created.id, file: gradient_png, filename: "gradient.png",
    type: ProofAge::MediaType::SELFIE)
  "accepted (204)"
rescue ProofAge::AuthenticationError
  raise
rescue ProofAge::APIError => e
  raise "unexpected #{e.status} #{e.code}" if e.status == 401
  "#{e.status} #{e.code} (signature accepted; the image has no face)"
end

check("wrong secret is refused") do
  bad = ProofAge::Client.new(secret_key: "sk_test_" + "0" * 56, retry_attempts: 1)
  bad.workspace.get
  raise "accepted a wrong secret"
rescue ProofAge::AuthenticationError => e
  "401 #{e.code}"
end

# --- a real webhook delivery ------------------------------------------------------------------
received = Queue.new
app = ProofAge::WebhookApp.new do |event, _env|
  received << event
end
statuses = Queue.new
recorder = ->(env) { app.call(env).tap { |status, _, _| statuses << status } }

server = Puma::Server.new(recorder, nil, min_threads: 1, max_threads: 4)
server.add_tcp_listener("127.0.0.1", 0)
port = server.connected_ports.first
server.run

tunnel_log = File.join(Dir.tmpdir, "proofage-live-tunnel-#{Process.pid}.log")
tunnel = Process.spawn("cloudflared", "tunnel", "--no-autoupdate", "--url", "http://127.0.0.1:#{port}",
  out: tunnel_log, err: tunnel_log)
subscription = nil
begin
  url = nil
  60.times do
    url = File.read(tunnel_log)[%r{https://[a-z0-9-]+\.trycloudflare\.com}] if File.exist?(tunnel_log)
    break if url
    sleep 1
  end
  raise "cloudflared printed no URL" unless url
  # WebhookApp refuses an unsigned request (checked locally; the tunnel's public DNS name may not
  # resolve on this machine yet, while ProofAge reaches it fine).
  check("WebhookApp refuses an unsigned request") do
    code = Net::HTTP.post(URI("http://127.0.0.1:#{port}/webhooks/proofage"), "{}", "Content-Type" => "application/json").code
    raise "got #{code}" unless code == "401"
    code
  end
  statuses.clear
  sleep 5 # let the quick tunnel register at the edge

  check("webhook_subscriptions.create") do
    subscription = client.webhook_subscriptions.create(url: "#{url}/webhooks/proofage")
    "#{subscription.id} -> #{subscription.url}"
  end

  check("webhook_subscriptions.list") do
    ids = client.webhook_subscriptions.list.data.map(&:id)
    raise "missing" unless ids.include?(subscription.id)
    "#{ids.size} subscription(s)"
  end

  check("verifications.set_test_outcome(approved)") do
    v = client.verifications.set_test_outcome(created.id, status: ProofAge::TestOutcome::APPROVED)
    v.status
  end

  check("real delivery verified by WebhookApp and answered 200") do
    deadline = Time.now + 120
    event = nil
    until Time.now > deadline
      e = received.pop(timeout: 5)
      next unless e
      if e.verification_id == created.id && e.status == "approved"
        event = e
        break
      end
    end
    raise "no approved delivery for #{created.id} within 120 s" unless event
    status = nil
    10.times { status = statuses.pop(timeout: 1) and break }
    raise "answered #{status.inspect}" unless status.to_i == 200
    "event #{event.event}, status #{event.status}, delivery #{event.delivery_id}, answered #{status}"
  end
ensure
  # Every subscription pointing at this run's tunnel, so one whose create succeeded on the server
  # but failed here is removed too.
  if url
    check("webhook_subscriptions.delete") do
      ours = client.webhook_subscriptions.list.data.select { |s| s.url.to_s.start_with?(url) }
      ours.each { |s| client.webhook_subscriptions.delete(s.id) }
      left = client.webhook_subscriptions.list.data.count { |s| s.url.to_s.start_with?(url) }
      raise "#{left} still listed" unless left.zero?
      "deleted #{ours.size}"
    end
  end
  begin
    Process.kill("TERM", tunnel)
  rescue
    nil
  end
  begin
    Process.wait(tunnel)
  rescue
    nil
  end
  File.delete(tunnel_log) if File.exist?(tunnel_log)
  server.stop(true)
end

check("verifications.get after the outcome") { client.verifications.get(created.id).status }

%w[document estimation].each do |name|
  check("verifications.#{name} (informational)") do
    r = client.verifications.public_send(name, created.id)
    r.to_h.keys.first(6).join(",")
  rescue ProofAge::APIError => e
    "#{e.status} #{e.code}"
  end
end

failed = RESULTS.reject(&:first)
puts
puts "#{RESULTS.size - failed.size}/#{RESULTS.size} passed"
exit(failed.empty? ? 0 : 1)
