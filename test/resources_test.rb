# frozen_string_literal: true

require "test_helper"
require "pathname"
require "tmpdir"

class ResourcesTest < Minitest::Test
  VID = "0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b"

  def setup
    @clock = FakeClock.new
  end

  def client_with(*answers, &default)
    @adapter = FakeAdapter.new(*answers, &default)
    build_client(@adapter, clock: @clock)
  end

  def request
    @adapter.requests.last
  end

  def body_json
    JSON.parse(request.body)
  end

  # --- workspace -------------------------------------------------------------------------

  def test_workspace_get_and_consent
    c = client_with(
      response(200, {"id" => "ws_1", "name" => "W", "flow_type" => "age", "mode" => "test", "age_mode" => nil, "age_threshold" => 18,
        "verification_type" => "age", "redirect_url" => nil, "webhook_url" => nil, "webhook_include_document_data" => true,
        "allow_expired_documents" => false, "allow_duplicate_accounts" => true, "future_field" => 1}),
      response(200, {"id" => 3, "version" => 3, "text_sha256" => "ab" * 32, "url" => "https://proofage.net/c"})
    )
    workspace = c.workspace.get
    assert_equal "GET", request.verb
    assert_instance_of ProofAge::WorkspaceInfo, workspace
    assert_equal [18, true], [workspace.age_threshold, workspace.webhook_include_document_data]
    assert_nil workspace.age_mode
    assert_equal 1, workspace[:future_field], "unknown fields are kept"
    consent = c.workspace.consent
    assert_equal "https://api.proofage.net/v1/consent", request.url
    assert_equal [3, "ab" * 32], [consent.id, consent.text_sha256]
  end

  # --- verifications ---------------------------------------------------------------------

  def test_create_sends_only_given_fields_and_returns_a_typed_object
    c = client_with(response(201, verification_json("url" => "https://idv.proofage.net/q/x", "status" => "created",
      "reauth" => {"reference_verification_id" => "r1", "reference_verified_at" => "2026-12-01T00:00:00Z"})))
    created = c.verifications.create(external_id: "order-42", external_metadata: {"plan" => "pro"}, callback_url: nil)
    assert_equal "POST", request.verb
    assert_equal({"external_id" => "order-42", "external_metadata" => {"plan" => "pro"}}, body_json)
    assert_instance_of ProofAge::CreatedVerification, created
    assert_equal "https://idv.proofage.net/q/x", created.url
    assert_equal "created", created.status
    assert_equal Time.utc(2026, 12, 1), created.reauth.reference_verified_at
    assert_instance_of ProofAge::DuplicateCheck, created.duplicate_check
    assert_equal true, created.duplicate_check.checked
    assert_equal [], created.duplicate_check.duplicates
    assert_nil created.erasure
    assert_nil created.reason
  end

  def test_create_without_arguments_sends_no_body_but_an_idempotency_key
    c = client_with(response(201, verification_json))
    c.verifications.create
    assert_nil request.body
    refute request.headers.key?("Content-Type")
    assert request.headers["Idempotency-Key"]
  end

  def test_list_joins_statuses_and_leaves_out_nil_values
    c = client_with(response(200, {"data" => [verification_json("external_metadata" => [])], "next_cursor" => "c2"}))
    page = c.verifications.list(status: %w[approved declined], limit: 100, cursor: "abc def")
    assert_equal "https://api.proofage.net/v1/verifications?cursor=abc%20def&limit=100&status=approved%2Cdeclined", request.url
    assert_instance_of ProofAge::VerificationList, page
    assert_instance_of ProofAge::Verification, page.data.first
    assert_equal [], page.data.first.external_metadata, "an empty PHP array arrives as an Array"
    assert_equal "c2", page.next_cursor

    c = client_with(response(200, {"data" => [], "next_cursor" => nil}))
    assert_nil c.verifications.list(status: "approved").next_cursor
    assert_equal "https://api.proofage.net/v1/verifications?status=approved", request.url
  end

  def test_list_without_filters_has_no_query
    c = client_with(response(200, {"data" => [], "next_cursor" => nil}))
    c.verifications.list
    assert_equal "https://api.proofage.net/v1/verifications", request.url
  end

  def test_get_returns_times_and_keeps_free_form_values_as_received
    erasure = {"erased_at" => "2026-12-06T10:05:00+00:00", "scope" => "personal_data", "reason" => "other", "requested_via" => "customer"}
    c = client_with(response(200, verification_json("erasure" => erasure)))
    v = c.verifications.get(VID)
    assert_equal "https://api.proofage.net/v1/verifications/#{VID}", request.url
    assert_equal Time.new(2026, 12, 6, 9, 59, 0, "+00:00"), v.created_at
    assert_kind_of Time, v.consent_accepted_at
    assert_equal({"plan" => "pro"}, v.external_metadata)
    assert_equal Time.new(2026, 12, 6, 10, 5, 0, "+00:00"), v.erasure.erased_at
    assert_equal "personal_data", v.erasure.scope
    assert_equal v.to_h["id"], v[:id]
    assert_equal "pro", v.dig(:external_metadata, "plan")
    assert_equal v, ProofAge::Verification.new(v.to_h)
  end

  def test_the_privacy_settings_and_the_deletion_date
    private_mode = {"privacy_mode" => "private", "private_discard_media" => true, "private_skip_device_signals" => false}
    protected_mode = {"privacy_mode" => "protected", "private_discard_media" => nil, "private_skip_device_signals" => nil}
    settings = ->(model) { [model.privacy_mode, model.private_discard_media, model.private_skip_device_signals] }
    c = client_with(
      response(200, {"id" => "ws_1", **private_mode}),
      response(200, {"id" => "ws_1", **protected_mode}),
      response(200, verification_json(private_mode.merge("private_data_deleted_at" => "2026-12-30T14:03:20+00:00"))),
      response(200, verification_json(protected_mode.merge("private_data_deleted_at" => nil)))
    )
    assert_equal ["private", true, false], settings.call(c.workspace.get)
    assert_equal ["protected", nil, nil], settings.call(c.workspace.get)
    v = c.verifications.get(VID)
    assert_equal ["private", true, false], settings.call(v)
    assert_equal Time.new(2026, 12, 30, 14, 3, 20, "+00:00"), v.private_data_deleted_at
    v = c.verifications.get(VID)
    assert_equal ["protected", nil, nil], settings.call(v)
    assert_nil v.private_data_deleted_at
  end

  def test_an_unparseable_timestamp_is_returned_as_the_string_received
    c = client_with(response(200, verification_json("created_at" => "yesterday-ish", "updated_at" => 12)))
    v = c.verifications.get(VID)
    assert_equal "yesterday-ish", v.created_at
    assert_equal 12, v.updated_at
  end

  def test_accept_consent
    c = client_with(response(200, {"consent_version_id" => 3, "consent_accepted_at" => "2026-12-06T10:00:00+00:00"}))
    result = c.verifications.accept_consent(VID, consent_version_id: 3, text_sha256: "ab" * 32)
    assert_equal "POST", request.verb
    assert_equal({"consent_version_id" => 3, "text_sha256" => "ab" * 32}, body_json)
    assert_equal 3, result.consent_version_id
    assert_kind_of Time, result.consent_accepted_at
    assert_raises(ArgumentError) { c.verifications.accept_consent(VID, consent_version_id: 3) }
  end

  def test_submit_block_face_and_subscription_delete_return_nil
    c = client_with(response(200, ""), response(204, nil), response(204, nil))
    assert_nil c.verifications.submit(VID)
    assert_equal "https://api.proofage.net/v1/verifications/#{VID}/submit", request.url
    assert_nil c.verifications.block_face(VID, reason_code: "underage", reason: "x")
    assert_equal({"reason_code" => "underage", "reason" => "x"}, body_json)
    assert_nil c.webhook_subscriptions.delete("whs_1")
    assert_equal "DELETE", request.verb
    assert_equal "https://api.proofage.net/v1/webhook-subscriptions/whs_1", request.url
  end

  def test_document_estimation_and_nested_types
    document = {
      "document" => {"type" => "passport", "issuing_country" => "DE", "issuing_subdivision" => nil,
                     "fields" => {"first_name" => "Erika", "last_name" => "M", "date_of_birth" => "1990-01-02", "document_number" => "C1"}},
      "media" => [{"id" => "m1", "type" => "document_front", "url" => "https://x/m1"}, {"id" => "m2", "type" => "selfie", "url" => nil}],
      "meta" => {"attempt_id" => "att_1"}
    }
    estimation = {"verification_id" => VID, "attempt_id" => "a1", "age_threshold" => {"minimum" => 18, "passed" => true, "confidence" => 0.97},
                  "gender" => {"value" => 0, "confidence" => 0.5}}
    c = client_with(response(200, document), response(200, estimation))
    doc = c.verifications.document(VID)
    assert_equal "passport", doc.document.type
    assert_equal "1990-01-02", doc.document.fields.date_of_birth
    assert_instance_of String, doc.document.fields.date_of_birth, "date-only fields stay Strings"
    assert_nil doc.document.fields.address
    assert_equal %w[m1 m2], doc.media.map(&:id)
    assert_nil doc.media.last.url
    assert_equal "att_1", doc.meta.attempt_id
    est = c.verifications.estimation(VID)
    assert_equal [18, true], [est.age_threshold.minimum, est.age_threshold.passed]
    assert_equal 0, est.gender.value
  end

  def test_erase_personal_data_and_set_test_outcome
    c = client_with(response(200, verification_json("erasure" => {"erased_at" => "2026-12-06T10:05:00+00:00"})),
      response(200, verification_json("status" => "declined")))
    erased = c.verifications.erase_personal_data(VID, reason_code: "data_subject_request")
    assert_equal "DELETE", request.verb
    assert_equal({"reason_code" => "data_subject_request"}, body_json)
    refute_nil erased.erasure
    outcome = c.verifications.set_test_outcome(VID, status: "declined", reason: "note")
    assert_equal({"status" => "declined", "reason" => "note"}, body_json)
    assert_equal "declined", outcome.status
    assert_raises(ArgumentError) { c.verifications.erase_personal_data(VID) }
    assert_raises(ArgumentError) { c.verifications.set_test_outcome(VID) }
  end

  def test_set_test_outcome_sends_document_only_when_given
    c = client_with(response(200, verification_json("status" => "approved")),
      response(200, verification_json("status" => "approved")))
    c.verifications.set_test_outcome(VID, status: "approved",
      document: {type: ProofAge::DocumentType::PASSPORT, first_name: "Erika", date_of_birth: "2010-01-31"})
    assert_equal({"status" => "approved",
                  "document" => {"type" => "passport", "first_name" => "Erika", "date_of_birth" => "2010-01-31"}}, body_json)
    c.verifications.set_test_outcome(VID, status: "approved")
    assert_equal({"status" => "approved"}, body_json)
  end

  def test_webhook_subscriptions
    sub = {"id" => "whs_1", "url" => "https://e.com/h", "statuses" => %w[approved], "include_document_data" => true, "created_at" => "2026-12-06T10:00:00+00:00"}
    c = client_with(response(201, sub), response(200, {"data" => [sub.merge("statuses" => nil)]}))
    created = c.webhook_subscriptions.create(url: "https://e.com/h", statuses: %w[approved], include_document_data: true)
    assert_equal({"url" => "https://e.com/h", "statuses" => ["approved"], "include_document_data" => true}, body_json)
    assert request.headers["Idempotency-Key"]
    assert_kind_of Time, created.created_at
    list = c.webhook_subscriptions.list
    assert_nil list.data.first.statuses
    assert_instance_of ProofAge::WebhookSubscription, list.data.first
    assert_raises(ArgumentError) { c.webhook_subscriptions.create }
  end

  def test_include_document_data_false_is_sent_as_a_json_boolean
    c = client_with(response(201, {"id" => "w", "url" => "u", "statuses" => nil, "include_document_data" => false, "created_at" => "x"}))
    c.webhook_subscriptions.create(url: "https://e.com/h", include_document_data: false)
    assert_equal false, body_json["include_document_data"]
  end

  def test_an_unknown_keyword_is_an_argument_error
    c = client_with
    assert_raises(ArgumentError) { c.verifications.create(external_idd: "x") }
    assert_raises(ArgumentError) { c.verifications.list(page: 2) }
  end

  # --- ids -------------------------------------------------------------------------------

  def test_ids_are_validated_and_escaped
    c = client_with
    [nil, "", ".", "..", "%2e", "%2E%2e"].each do |bad|
      assert_raises(ArgumentError, bad.inspect) { c.verifications.get(bad) }
    end
    assert_raises(ArgumentError) { c.webhook_subscriptions.delete("") }
    assert_raises(ArgumentError) { c.verifications.download_media(VID, "") }
    assert_raises(ArgumentError) { c.verifications.download_media(VID, "..") }
    assert_empty @adapter.requests

    c = client_with(response(200, verification_json))
    c.verifications.get("a b/c?d#é")
    assert_equal "https://api.proofage.net/v1/verifications/a%20b%2Fc%3Fd%23%C3%A9", request.url
  end

  # --- upload ----------------------------------------------------------------------------

  def parse_multipart(req)
    boundary = req.headers["Content-Type"][/boundary=(\h+)/, 1]
    parts = req.body.split("--#{boundary}").reject { |p| p.strip.empty? || p.strip == "--" }
    parts.map do |part|
      head, content = part.sub(/\A\r\n/, "").split("\r\n\r\n", 2)
      [head, content.sub(/\r\n\z/, "")]
    end
  end

  def test_upload_media_builds_one_multipart_body_and_signs_the_fields_and_the_file_hash
    c = client_with(response(200, ""))
    jpeg = "\xFF\xD8\xFF\xE0JFIF".b + "data".b
    assert_nil c.verifications.upload_media(VID, file: jpeg, type: "document", side: "front", document: "passport", filename: "front.jpg")
    assert_equal "POST", request.verb
    assert_match %r{\Amultipart/form-data; boundary=\h{32}\z}, request.headers["Content-Type"]
    parts = parse_multipart(request)
    assert_equal %w[document side type file], parts.map { |head, _| head[/name="(\w+)"/, 1] }
    file_head, file_body = parts.last
    assert_includes file_head, 'filename="front.jpg"'
    assert_includes file_head, "Content-Type: image/jpeg"
    assert_equal jpeg, file_body.b
    canonical = "#{request.headers["X-Timestamp"]}.POST/v1/verifications/#{VID}/media\ndocument=passport&side=front&type=document\n" + ProofAge::Signing.sha256_hex(jpeg)
    assert_equal OpenSSL::HMAC.hexdigest("SHA256", SECRET, canonical), request.headers["X-HMAC-Signature"]
    assert_equal Encoding::BINARY, request.body.encoding
  end

  def test_every_attempt_of_an_upload_sends_the_same_bytes_with_a_fresh_signature
    c = client_with(response(429, {"error" => {"code" => "RATE_LIMIT"}}), response(200, ""))
    c.verifications.upload_media(VID, file: "bytes".b, type: "selfie")
    first, second = @adapter.requests
    assert_equal first.body, second.body
    assert_equal first.headers["Content-Type"], second.headers["Content-Type"]
    refute_equal first.headers["X-HMAC-Signature"], second.headers["X-HMAC-Signature"]
  end

  def test_upload_media_accepts_io_pathname_and_bytes_but_never_a_path_string
    png = "\x89PNG\r\n\x1A\nrest".b
    Dir.mktmpdir do |dir|
      path = File.join(dir, "selfie.png")
      File.binwrite(path, png)
      sources = {
        "File" => File.open(path, "rb"), "text-mode File" => File.open(path, "r"), "Pathname" => Pathname.new(path),
        "StringIO" => StringIO.new(png.dup), "bytes" => png
      }
      sources.each do |label, source|
        c = client_with(response(200, ""))
        c.verifications.upload_media(VID, file: source, type: "selfie")
        head, body = parse_multipart(request).last
        assert_equal png, body.b, label
        assert_includes head, "Content-Type: image/png", label
        source.close if source.respond_to?(:close)
      end

      # A String is bytes, never a path: the path text itself is uploaded.
      c = client_with(response(200, ""))
      c.verifications.upload_media(VID, file: path, type: "selfie")
      _, body = parse_multipart(request).last
      assert_equal path.b, body.b
    end
  end

  def test_an_io_is_rewound_before_reading_and_a_failing_rewind_is_ignored
    io = StringIO.new("abcdef".b)
    io.read(3)
    c = client_with(response(200, ""))
    c.verifications.upload_media(VID, file: io, type: "selfie")
    assert_equal "abcdef", parse_multipart(request).last.last

    unseekable = Class.new do
      def read = "xyz"
      def rewind = raise(Errno::ESPIPE)
    end.new
    c = client_with(response(200, ""))
    c.verifications.upload_media(VID, file: unseekable, type: "selfie")
    assert_equal "xyz", parse_multipart(request).last.last
  end

  def test_an_uploaded_file_object_supplies_its_name_and_content_type
    uploaded = Struct.new(:original_filename, :content_type, :io) do
      def read = io.read
      def rewind = io.rewind
    end.new("Mein Pass é.jpg", "image/heic", StringIO.new("data".b))
    c = client_with(response(200, ""))
    c.verifications.upload_media(VID, file: uploaded, type: "selfie")
    head, = parse_multipart(request).last
    assert_includes head, 'filename="Mein Pass %C3%A9.jpg"'
    assert_includes head, "Content-Type: image/heic"
  end

  def test_filename_and_content_type_defaults_and_sanitising
    c = client_with(response(200, ""))
    c.verifications.upload_media(VID, file: StringIO.new("x"), type: "selfie")
    head, = parse_multipart(request).last
    assert_includes head, 'filename="upload.bin"'
    assert_includes head, "Content-Type: application/octet-stream"

    c = client_with(response(200, ""))
    c.verifications.upload_media(VID, file: "x", type: "selfie", filename: "a\"b\\c\r\nd.jpg", content_type: "image/x\r\nEvil: 1")
    head, = parse_multipart(request).last
    assert_includes head, 'filename="a_b_c__d.jpg"'
    assert_equal 1, head.scan("Content-Type:").size
    refute_includes head, "\r\nEvil"
  end

  def test_content_type_sniffing
    {
      "\xFF\xD8\xFF\xE0".b => "image/jpeg", "\x89PNG\r\n\x1A\n".b => "image/png", "RIFF\x00\x00\x00\x00WEBPVP8 ".b => "image/webp",
      "\x00\x00\x00\x18ftypheic".b => "image/heic", "\x00\x00\x00\x18ftypmif1".b => "image/heic", "%PDF-1.7".b => "application/pdf",
      "GIF89a".b => "application/octet-stream", "".b => "application/octet-stream"
    }.each do |bytes, type|
      assert_equal type, ProofAge::Multipart.sniff_content_type(bytes), bytes.inspect
    end
  end

  def test_upload_media_argument_errors
    c = client_with
    assert_raises(ArgumentError) { c.verifications.upload_media(VID, file: 42, type: "selfie") }
    assert_raises(ArgumentError) { c.verifications.upload_media(VID, file: "x", type: :selfie) }
    assert_raises(ArgumentError) { c.verifications.upload_media(VID, file: "x", type: "document", side: :front) }
    assert_raises(ArgumentError) { c.verifications.upload_media(VID, file: "x", type: nil) }
    assert_raises(ArgumentError) { c.verifications.upload_media(VID, file: "x") }
    assert_raises(ArgumentError) { c.verifications.upload_media("", file: "x", type: "selfie") }
    assert_raises(Errno::ENOENT) { c.verifications.upload_media(VID, file: Pathname.new("/no/such/file.jpg"), type: "selfie") }
    assert_empty @adapter.requests
  end

  # --- downloads -------------------------------------------------------------------------

  def test_download_media_to_writes_a_temp_file_and_renames_it
    Dir.mktmpdir do |dir|
      target = File.join(dir, "front.jpg")
      File.write(target, "old")
      c = client_with(response(200, "NEWBYTES".b, "content-type" => "image/jpeg"))
      assert_equal target, c.verifications.download_media_to(VID, "m1", target)
      assert_equal "NEWBYTES", File.binread(target)
      assert_equal ["front.jpg"], Dir.children(dir)
    end
  end

  def test_download_media_to_leaves_no_file_on_failure_and_keeps_the_old_one
    Dir.mktmpdir do |dir|
      target = File.join(dir, "front.jpg")
      File.write(target, "old")
      c = client_with(response(404, {"error" => {"code" => "MEDIA_NOT_FOUND"}}))
      assert_raises(ProofAge::NotFoundError) { c.verifications.download_media_to(VID, "m1", target) }
      assert_equal "old", File.read(target)
      assert_equal ["front.jpg"], Dir.children(dir)

      c = client_with(ProofAge::HTTP::Error.new("reset"))
      assert_raises(ProofAge::TransportError) { c.verifications.download_media_to(VID, "m1", File.join(dir, "new.jpg")) }
      assert_equal ["front.jpg"], Dir.children(dir)
    end
  end

  def test_a_failure_mid_download_leaves_no_file
    Dir.mktmpdir do |dir|
      adapter = Class.new do
        def call(_request)
          yield "part1"
          raise ProofAge::HTTP::Error, "dropped"
        end
      end.new
      c = build_client(adapter, clock: @clock)
      assert_raises(ProofAge::TransportError) { c.verifications.download_media_to(VID, "m1", File.join(dir, "x.jpg")) }
      assert_empty Dir.children(dir)
    end
  end

  # --- models ----------------------------------------------------------------------------

  def test_model_equality_inspect_and_enum_constants
    a = ProofAge::ConsentInfo.new({"id" => 1, "version" => 2, "text_sha256" => "x", "url" => "u", "new" => 1})
    assert_equal a, ProofAge::ConsentInfo.new(a.to_h.dup)
    refute_equal a, ProofAge::ConsentInfo.new({})
    assert_includes a.inspect, "text_sha256=\"x\""
    assert_equal({"id" => 1, "version" => 2, "text_sha256" => "x", "url" => "u", "new" => 1}, a.to_h)
    assert_equal "approved", ProofAge::VerificationStatus::APPROVED
    assert_includes ProofAge::VerificationStatus::ALL, "documents_required"
    assert_equal "F", ProofAge::DocumentGender::FEMALE
    assert_nil ProofAge::Verification.new({}).status
  end

  def page_answer(ids, next_cursor)
    response(200, {"data" => ids.map { |id| verification_json("id" => id) }, "next_cursor" => next_cursor})
  end

  def test_each_without_a_block_returns_an_enumerator
    c = client_with(page_answer(%w[a b], "c2"), page_answer(%w[c], nil))
    enumerator = c.verifications.each(limit: 2)
    assert_kind_of Enumerator, enumerator
    assert_empty @adapter.requests, "nothing is fetched until the enumerator is used"
    assert_equal %w[a b], enumerator.first(2).map(&:id)
    assert_equal 1, @adapter.requests.size
    c = client_with(page_answer(%w[a b], "c2"), page_answer(%w[c], nil))
    assert_equal %w[a b c], c.verifications.each(limit: 2).lazy.map(&:id).to_a
  end

  def test_each_with_a_block_yields_every_verification_and_returns_nil
    c = client_with(page_answer(%w[a], "c2"), page_answer(%w[b], nil))
    seen = []
    assert_nil(c.verifications.each(status: "approved") { |v| seen << v })
    assert_equal %w[a b], seen.map(&:id)
    assert_instance_of ProofAge::Verification, seen.first
    assert_includes @adapter.requests.last.url, "cursor=c2"
    assert_includes @adapter.requests.last.url, "status=approved"
  end

  def test_each_continues_past_an_empty_page_that_has_a_cursor
    c = client_with(page_answer([], "c2"), page_answer(%w[a], nil))
    assert_equal %w[a], c.verifications.each.map(&:id)
    assert_equal 2, @adapter.requests.size
  end

  def test_each_raises_the_error_of_a_later_page_after_yielding_the_first
    c = client_with(page_answer(%w[a], "c2"), response(404, {"message" => "gone"}))
    seen = []
    assert_raises(ProofAge::NotFoundError) { c.verifications.each { |v| seen << v.id } }
    assert_equal %w[a], seen
    assert_equal 2, @adapter.requests.size
  end

  def test_each_stops_with_an_error_on_a_cursor_it_has_already_seen
    c = client_with(page_answer(%w[a], "c2"), page_answer(%w[b], "c3"), page_answer(%w[c], "c2"), page_answer(%w[never], nil))
    seen = []
    error = assert_raises(ProofAge::Error) { c.verifications.each { |v| seen << v.id } }
    assert_includes error.message, "c2"
    assert_equal %w[a b c], seen
    assert_equal 3, @adapter.requests.size
  end

  def test_each_stops_when_the_api_returns_the_starting_cursor
    c = client_with(page_answer(%w[a], "start"), page_answer(%w[never], nil))
    assert_raises(ProofAge::Error) { c.verifications.each(cursor: "start").to_a }
    assert_equal 1, @adapter.requests.size
  end

  def test_each_ends_on_an_empty_next_cursor
    c = client_with(page_answer(%w[a], ""), page_answer(%w[never], nil))
    assert_equal %w[a], c.verifications.each.map(&:id)
    assert_equal 1, @adapter.requests.size
  end

  def test_each_enumerator_starts_from_page_one_every_time
    c = client_with(page_answer(%w[a], "c2"), page_answer(%w[b], nil), page_answer(%w[a], "c2"), page_answer(%w[b], nil))
    enumerator = c.verifications.each
    assert_equal %w[a b], enumerator.map(&:id)
    assert_equal %w[a b], enumerator.map(&:id)
    refute_includes @adapter.requests[2].url, "cursor="
  end
end
