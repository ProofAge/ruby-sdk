# frozen_string_literal: true

require "test_helper"
require "support/stand_in"
require "tmpdir"
require "proofage/adapters/faraday"

# The whole client against test/stand-in/stand-in.mjs: an independent implementation of the
# API's signature check, in another language, that rebuilds the canonical string from the raw
# request target. Every scenario runs through the default Net::HTTP adapter and through the
# Faraday adapter.
module EndToEndScenarios
  VID = StandIn::VERIFICATION_ID
  ALL_BYTES = (0..255).to_a.pack("C*") * 4

  def stand_in
    StandIn.shared
  end

  def setup
    skip "node is not installed" unless StandIn.available?
    stand_in.reset
  end

  def new_client(server = stand_in, **options)
    ProofAge::Client.new(
      api_key: StandIn::API_KEY, secret_key: StandIn::SECRET_KEY, base_url: server.base_url, adapter: make_adapter,
      retry_delay: 0.01, **options
    )
  end

  def accepted_uris
    stand_in.accepted.map { |entry| entry["requestUri"] }
  end

  def test_every_method_is_accepted_by_the_independent_stand_in
    c = new_client
    c.workspace.get
    consent = c.workspace.consent
    created = c.verifications.create(external_id: "order-42", external_metadata: {"plan" => "pro", "note" => "é/<&>"})
    assert_equal "https://idv.proofage.net/q/AB12cd34Ef", created.url
    assert_equal({"plan" => "pro", "note" => "é/<&>"}, created.external_metadata)
    page = c.verifications.list(status: %w[approved declined], external_id: "a b+c/é", limit: 50, cursor: "x y")
    assert_equal "cursor-2", page.next_cursor
    assert_equal "approved", c.verifications.get(VID).status
    assert_equal consent.id, c.verifications.accept_consent(VID, consent_version_id: consent.id, text_sha256: consent.text_sha256).consent_version_id
    assert_nil c.verifications.upload_media(VID, file: ALL_BYTES, type: "document", side: "front", document: "passport", filename: "ünï.jpg")
    assert_nil c.verifications.submit(VID)
    doc = c.verifications.document(VID)
    assert_equal "Erika", doc.document.fields.first_name
    media_id = doc.media.first.id

    downloaded = c.verifications.download_media(VID, media_id)
    assert_equal ALL_BYTES.bytes, downloaded.bytes, "the download is byte-exact"
    assert_equal Encoding::BINARY, downloaded.encoding
    chunks = []
    assert_nil c.verifications.download_media(VID, media_id) { |chunk| chunks << chunk }
    assert_equal ALL_BYTES.bytes, chunks.join.bytes
    Dir.mktmpdir do |dir|
      path = File.join(dir, "front.bin")
      assert_equal path, c.verifications.download_media_to(VID, media_id, path)
      assert_equal ALL_BYTES.bytes, File.binread(path).bytes
    end

    assert_equal true, c.verifications.estimation(VID).age_threshold.passed
    assert_nil c.verifications.block_face(VID, reason_code: "underage", reason: "x")
    erased = c.verifications.erase_personal_data(VID, reason_code: "data_subject_request")
    assert_equal "data_subject_request", erased.erasure.reason
    assert_equal "declined", c.verifications.set_test_outcome(VID, status: "declined").status
    sub = c.webhook_subscriptions.create(url: "https://example.com/hook", statuses: %w[approved], include_document_data: true)
    assert_equal "whs_1", sub.id
    assert_equal ["whs_1"], c.webhook_subscriptions.list.data.map(&:id)
    assert_nil c.webhook_subscriptions.delete("whs_1")

    assert_empty stand_in.refused.map { |e| [e["requestUri"], e["verdict"]] }, "every request was accepted"
    assert_equal 19, stand_in.accepted.size, "19 calls, one request each"
    stand_in.log.each do |entry|
      assert_equal "ruby/#{ProofAge::VERSION}", entry["sdk"]
      assert_match(%r{\AProofAge-Ruby/}, entry["userAgent"])
    end
  end

  def test_bytes_on_the_wire_are_exactly_what_was_signed
    c = new_client
    c.verifications.list(external_id: "a b+c/é", status: "approved", cursor: "~-_.*'()!")
    assert_equal "/v1/verifications?cursor=~-_.%2A%27%28%29%21&external_id=a%20b%2Bc%2F%C3%A9&status=approved", accepted_uris.last
    c.request(:get, "verifications", query: {"b" => "2", "a" => "x y", "é" => "ü"})
    assert_equal "/v1/verifications?a=x%20y&b=2&%C3%A9=%C3%BC", accepted_uris.last
    assert_raises(ProofAge::NotFoundError) { c.verifications.get("id with space") } # a 404 from a request the stand-in accepted
    assert_equal "/v1/verifications/id%20with%20space", accepted_uris.last
    assert_empty stand_in.refused
  end

  def test_a_tampered_request_is_refused_so_the_stand_in_is_not_a_rubber_stamp
    uri = URI("#{stand_in.base_url}/v1/verifications")
    timestamp = Time.now.to_i.to_s
    signed_body = '{"external_id":"a"}'
    canonical = "#{timestamp}.POST/v1/verifications#{signed_body}"
    request = Net::HTTP::Post.new(uri, "Content-Type" => "application/json", "X-API-Key" => StandIn::API_KEY, "X-Timestamp" => timestamp,
      "X-HMAC-Signature" => OpenSSL::HMAC.hexdigest("SHA256", StandIn::SECRET_KEY, canonical), "Idempotency-Key" => "k-1")
    request.body = '{"external_id":"b"}'
    response = Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }
    assert_equal "401", response.code
    request.body = signed_body
    response = Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }
    assert_equal "201", response.code, "the same request with the signed body is accepted"
  end

  def test_a_wrong_secret_is_refused_with_authentication_error
    c = ProofAge::Client.new(api_key: StandIn::API_KEY, secret_key: "sk_wrong", base_url: stand_in.base_url, adapter: make_adapter)
    error = assert_raises(ProofAge::AuthenticationError) { c.workspace.get }
    assert_equal "INVALID_SIGNATURE", error.code
    assert_equal 1, stand_in.log.size
    assert_includes stand_in.log.first["verdict"], "does not match"
  end

  def test_a_proxy_path_prefix_is_not_signed
    server = StandIn.start(prefix: "/proofage-proxy")
    c = new_client(server)
    assert_equal "ws_1", c.workspace.get.id
    assert_equal "/proofage-proxy/v1/workspace", server.accepted.last["requestUri"]
    # Without the prefix the stand-in, which plays the proxy, does not know the path.
    bare = ProofAge::Client.new(api_key: StandIn::API_KEY, secret_key: StandIn::SECRET_KEY, base_url: "http://127.0.0.1:#{server.port}",
      adapter: make_adapter, retry_attempts: 1)
    assert_raises(ProofAge::NotFoundError) { bare.workspace.get }
  ensure
    server&.stop
  end

  def test_a_clock_ten_minutes_off_is_learned_from_the_date_header
    stand_in.clock_offset(-600)
    c = new_client
    assert_equal "ws_1", c.workspace.get.id
    assert_equal "ws_1", c.workspace.get.id
    entries = stand_in.log
    assert_equal ["X-Timestamp is outside the window", "accepted", "accepted"], entries.map { |e| e["verdict"] }
    assert_in_delta(-600, entries.last["timestamp"].to_i - Time.now.to_i, 3)
  end

  def test_get_is_retried_on_a_5xx_and_a_create_keeps_its_idempotency_key
    stand_in.inject({match: "GET /v1/workspace", status: 500, body: "{}"})
    c = new_client
    assert_equal "ws_1", c.workspace.get.id
    stand_in.reset
    stand_in.inject({match: "POST /v1/verifications", status: 503, body: '{"error":{"code":"DOWN"}}'})
    created = c.verifications.create(external_id: "once")
    assert_equal "once", created.external_id
    posts = stand_in.log.select { |e| e["method"] == "POST" }
    assert_equal 2, posts.size
    assert_equal posts.first["idempotencyKey"], posts.last["idempotencyKey"]
    refute_equal posts.first["signature"], posts.last["signature"]
    refute_equal posts.first["timestamp"], posts.last["timestamp"]
  end

  def test_a_replayed_request_is_resent_once_in_the_next_second
    stand_in.inject({match: "POST /v1/verifications/#{VID}/submit", status: 401, before_auth: true,
      body: '{"error":{"code":"REPLAYED_REQUEST","message":"replayed"}}'})
    c = new_client(retry_attempts: 1)
    assert_nil c.verifications.submit(VID)
    stamps = stand_in.log.map { |e| e["timestamp"].to_i }
    assert_equal 2, stamps.size
    assert_operator stamps.last, :>, stamps.first
  end

  def test_two_identical_calls_in_a_row_never_leave_a_replay_refusal_behind
    c = new_client
    2.times { assert_nil c.verifications.submit(VID) }
    assert_empty stand_in.refused.reject { |e| e["verdict"] == "replayed request" }
    assert_equal 2, stand_in.accepted.size
  end

  def test_429_waits_for_retry_after_then_succeeds
    stand_in.inject({match: "GET /v1/workspace", status: 429, body: '{"error":{"code":"RATE_LIMIT"}}', headers: {"retry-after" => "1"}})
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    new_client.workspace.get
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :>=, 0.9
    assert_equal 2, stand_in.log.size
  end

  def test_error_bodies_become_typed_errors
    c = new_client
    stand_in.inject({match: "GET /v1/consent", status: 422, body: '{"message":"bad","errors":{"x":["no"]}}'})
    error = assert_raises(ProofAge::ValidationError) { c.workspace.consent }
    assert_equal({"x" => ["no"]}, error.validation_errors)
    error = assert_raises(ProofAge::NotFoundError) { c.request(:get, "nothing-here") }
    assert_equal "NOT_FOUND", error.code
  end

  def test_a_redirect_is_never_followed
    stand_in.inject({match: "GET /v1/workspace", status: 302, body: "", headers: {"location" => "http://127.0.0.1:1/elsewhere"}})
    error = assert_raises(ProofAge::UnexpectedResponseError) { new_client.workspace.get }
    assert_equal 302, error.status
    assert_equal 1, stand_in.log.size
  end

  def test_a_download_error_is_json_and_never_retried
    stand_in.inject({match: "GET /v1/verifications/#{VID}/media/", status: 404, body: '{"error":{"code":"MEDIA_NOT_FOUND","message":"gone"}}'})
    error = assert_raises(ProofAge::NotFoundError) { new_client.verifications.download_media(VID, "media-1") }
    assert_equal "MEDIA_NOT_FOUND", error.code
    assert_equal 1, stand_in.log.size
    assert_equal "application/json, */*;q=0.8", stand_in.log.first["accept"]
  end

  def test_a_body_less_post_carries_content_length_zero_and_no_content_type
    new_client.verifications.submit(VID)
    entry = stand_in.log.last
    assert_equal "0", entry["contentLength"]
    assert_nil entry["contentType"]
  end

  def test_an_exception_from_a_download_block_is_not_a_transport_error
    c = new_client(retry_attempts: 3)
    c.verifications.upload_media(VID, file: ALL_BYTES, type: "selfie") # so that the download has chunks
    [Errno::ENOSPC.new("No space left on device"), IOError.new("closed stream"), Timeout::Error.new("block timeout")].each do |failure|
      error = assert_raises(failure.class, failure.class.to_s) { c.verifications.download_media(VID, "media-1") { |_chunk| raise failure } }
      assert_same failure, error, "the caller's own exception, unchanged"
    end
    # The connection that was half read is gone; the next call gets its own answer.
    assert_equal "ws_1", c.workspace.get.id
  end

  def test_threads_share_one_client
    c = new_client
    results = Array.new(8) { |i| Thread.new { Array.new(5) { c.verifications.get(VID).id } } }.flat_map(&:value)
    assert_equal [VID], results.uniq
    assert_empty stand_in.refused
  end
end

class EndToEndNetHttpTest < Minitest::Test
  include EndToEndScenarios

  def make_adapter
    ProofAge::HTTP::NetHTTPAdapter.new
  end
end

class EndToEndFaradayTest < Minitest::Test
  include EndToEndScenarios

  def make_adapter
    ProofAge::Adapters::Faraday.new
  end
end
