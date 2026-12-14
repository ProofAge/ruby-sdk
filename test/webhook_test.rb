# frozen_string_literal: true

require "test_helper"

class WebhookTest < Minitest::Test
  PK = "pk_test_webhook"
  SK = "sk_test_webhook_secret"
  NOW = 1_800_000_000
  BODY = '{"verification_id":"0192a3b4","event":"status.updated","status":"approved","external_id":"order-42","external_metadata":{"plan":"pro"},"reason":null,"timestamp":"2026-12-06T10:00:00+00:00"}'

  def verify(body: BODY, signature: :sign, timestamp: NOW, auth_client: PK, **options)
    ts = timestamp.to_s
    signature = ProofAge::Webhook.sign(body, secret_key: SK, timestamp: ts) if signature == :sign
    options = {api_key: PK, secret_key: SK, now: NOW}.merge(options)
    ProofAge::Webhook.verify_signature!(raw_body: body, signature: signature, timestamp: ts, auth_client: auth_client, **options)
  end

  def assert_refused(code, status = 401, message = nil, &block)
    error = assert_raises(ProofAge::WebhookVerificationError, message, &block)
    assert_equal code, error.code, message
    assert_equal status, error.http_status, message
    refute_includes error.message, SK
    error
  end

  def clean_env(extra = {}, &block)
    with_env({"PROOFAGE_API_KEY" => nil, "PROOFAGE_SECRET_KEY" => nil, "PROOFAGE_WEBHOOK_TOLERANCE" => nil}.merge(extra), &block)
  end

  # --- the checks, in order --------------------------------------------------------------

  def test_a_valid_delivery_verifies
    assert verify
  end

  def test_presence_checks_come_first_in_order
    assert_refused("MISSING_SIGNATURE") { verify(signature: "", timestamp: "", auth_client: "") }
    assert_refused("MISSING_SIGNATURE") { verify(signature: nil) }
    assert_refused("MISSING_TIMESTAMP") { verify(timestamp: "", auth_client: "") }
    assert_refused("MISSING_AUTH_CLIENT") { verify(auth_client: "") }
    assert_refused("MISSING_AUTH_CLIENT") { verify(auth_client: nil) }
  end

  def test_missing_keys_are_a_configuration_error_after_the_presence_checks_and_answer_500
    clean_env do
      assert_refused("CONFIGURATION_ERROR", 500) { verify(api_key: nil, secret_key: nil) }
      assert_refused("CONFIGURATION_ERROR", 500) { verify(api_key: PK, secret_key: nil) }
      assert_refused("CONFIGURATION_ERROR", 500) { verify(api_key: "", secret_key: SK) }
      assert_refused("MISSING_SIGNATURE") { verify(api_key: nil, secret_key: nil, signature: "") }
      assert_refused("MISSING_TIMESTAMP") { verify(api_key: nil, secret_key: nil, timestamp: "") }
      assert_refused("MISSING_AUTH_CLIENT") { verify(api_key: nil, secret_key: nil, auth_client: "") }
    end
  end

  def test_auth_client_must_equal_the_api_key
    assert_refused("INVALID_AUTH_CLIENT") { verify(auth_client: "pk_other") }
    assert_refused("INVALID_AUTH_CLIENT") { verify(auth_client: PK + "x") }
    assert_refused("INVALID_AUTH_CLIENT") { verify(auth_client: PK[0..-2]) }
  end

  def test_the_timestamp_must_be_one_to_twelve_ascii_digits
    ["12a", "-5", "1.5", " 1", "1 ", "+1", "١٢٣", "1234567890123", "abc", "1e9"].each do |bad|
      assert_refused("MISSING_TIMESTAMP", 401, bad.inspect) { verify(timestamp: bad, signature: "x" * 64) }
    end
    assert verify(timestamp: 1_800_000_000, now: 1_800_000_000)
    assert verify(timestamp: "000001800000000".sub(/\A0{3}/, ""), now: 1_800_000_000, signature: ProofAge::Webhook.sign(BODY, secret_key: SK, timestamp: "0001800000000".sub(/\A0/, "")))
  end

  def test_the_time_window_is_symmetric
    assert verify(timestamp: NOW - 300)
    assert verify(timestamp: NOW + 300)
    assert_refused("TIMESTAMP_TOO_OLD") { verify(timestamp: NOW - 301) }
    assert_refused("TIMESTAMP_TOO_OLD") { verify(timestamp: NOW + 301) }
  end

  def test_the_signature_must_match
    assert_refused("INVALID_SIGNATURE") { verify(signature: "0" * 64) }
    assert_refused("INVALID_SIGNATURE") { verify(signature: ProofAge::Webhook.sign(BODY + " ", secret_key: SK, timestamp: NOW)) }
    assert_refused("INVALID_SIGNATURE") { verify(signature: ProofAge::Webhook.sign(BODY, secret_key: "other", timestamp: NOW)) }
    assert_refused("INVALID_SIGNATURE") { verify(signature: ProofAge::Webhook.sign(BODY, secret_key: SK, timestamp: NOW - 1)) }
    assert_refused("INVALID_SIGNATURE") { verify(body: BODY.sub("approved", "declined"), signature: ProofAge::Webhook.sign(BODY, secret_key: SK, timestamp: NOW)) }
  end

  def test_the_signature_is_over_the_timestamp_header_exactly_as_received
    padded = "0001800000000".sub(/\A0/, "")
    assert_equal 12, padded.length
    sig = ProofAge::Webhook.sign(BODY, secret_key: SK, timestamp: padded)
    assert verify(timestamp: padded, signature: sig, now: NOW)
  end

  def test_an_empty_body_is_signed_as_the_empty_string
    assert verify(body: "")
    assert verify(body: nil, signature: ProofAge::Webhook.sign("", secret_key: SK, timestamp: NOW))
  end

  # --- repeated and malformed headers ----------------------------------------------------

  def test_repeated_headers_are_refused_before_anything_else
    good = ProofAge::Webhook.sign(BODY, secret_key: SK, timestamp: NOW)
    [[good, good], [good], good + "," + good, "#{good}, #{good}"].each do |sig|
      next if sig == [good]
      assert_refused("INVALID_SIGNATURE", 401, sig.inspect) { verify(signature: sig) }
    end
    assert_refused("INVALID_SIGNATURE") { verify(timestamp: "#{NOW},#{NOW}") }
    assert_refused("INVALID_SIGNATURE") { verify(auth_client: "#{PK}, #{PK}") }
    assert_refused("INVALID_SIGNATURE") do
      ProofAge::Webhook.verify_signature!(raw_body: BODY, signature: [good, good], timestamp: NOW.to_s, auth_client: PK, api_key: PK, secret_key: SK, now: NOW)
    end
    assert_refused("INVALID_SIGNATURE") do
      ProofAge::Webhook.verify_signature!(raw_body: BODY, signature: good, timestamp: [NOW.to_s, NOW.to_s], auth_client: PK, api_key: PK, secret_key: SK, now: NOW)
    end
    assert_refused("INVALID_SIGNATURE") do
      ProofAge::Webhook.verify_signature!(raw_body: BODY, signature: good, timestamp: NOW.to_s, auth_client: [PK, PK], api_key: PK, secret_key: SK, now: NOW)
    end
  end

  def test_an_invalid_utf8_header_is_a_401_never_an_exception
    good = ProofAge::Webhook.sign(BODY, secret_key: SK, timestamp: NOW)
    bad = "\xFF\xFE\xC3"
    assert_refused("INVALID_SIGNATURE") { verify(signature: bad) }
    assert_refused("INVALID_SIGNATURE") { verify(signature: bad.b) }
    assert_refused("MISSING_TIMESTAMP") { verify(timestamp: bad, signature: good) }
    assert_refused("INVALID_AUTH_CLIENT") { verify(auth_client: bad) }
  end

  # --- tolerance -------------------------------------------------------------------------

  def test_the_default_tolerance_is_300_and_the_environment_can_widen_it
    clean_env do
      assert_refused("TIMESTAMP_TOO_OLD") { verify(timestamp: NOW - 301) }
    end
    clean_env("PROOFAGE_WEBHOOK_TOLERANCE" => "600") do
      assert verify(timestamp: NOW - 500)
      assert_refused("TIMESTAMP_TOO_OLD") { verify(timestamp: NOW - 601) }
    end
    ["0", "-5", "abc", "", "1.5", "  "].each do |junk|
      clean_env("PROOFAGE_WEBHOOK_TOLERANCE" => junk) do
        assert_refused("TIMESTAMP_TOO_OLD", 401, junk.inspect) { verify(timestamp: NOW - 301) }
      end
    end
  end

  def test_explicit_tolerances
    assert verify(timestamp: NOW - 10, tolerance: 10)
    assert_refused("TIMESTAMP_TOO_OLD") { verify(timestamp: NOW - 11, tolerance: 10) }
    assert verify(timestamp: NOW - 10, tolerance: 10.5)
    assert_refused("TIMESTAMP_TOO_OLD") { verify(timestamp: NOW - 11, tolerance: 10.5) }
    assert verify(timestamp: NOW - 3000, tolerance: 3600)
    assert verify(timestamp: NOW - 3000, tolerance: Rational(3600))
    duration = Struct.new(:to_f).new(3600.0)
    assert verify(timestamp: NOW - 3000, tolerance: duration)
  end

  def test_every_bad_explicit_tolerance_raises_and_never_switches_the_check_off
    [0, -1, 0.0, -0.5, Float::NAN, Float::INFINITY, -Float::INFINITY, "300", "", Complex(1, 0), Complex(300, 2), true, :sym, Object.new, Time.now,
      Struct.new(:to_f).new(Float::INFINITY), Struct.new(:to_f).new(0.0)].each do |bad|
      assert_raises(ArgumentError, bad.inspect) { verify(timestamp: NOW - 301, tolerance: bad) }
      assert_raises(ArgumentError, bad.inspect) { ProofAge::Webhook.verify!(BODY, {}, tolerance: bad) }
      assert_raises(ArgumentError, bad.inspect) { ProofAge::WebhookApp.new(tolerance: bad) {} }
    end
  end

  def test_nil_tolerance_still_refuses_a_stale_timestamp
    assert_refused("TIMESTAMP_TOO_OLD") { verify(timestamp: NOW - 301, tolerance: nil) }
  end

  # --- canonical-JSON fallback -----------------------------------------------------------

  def test_a_body_re_encoded_in_transit_still_verifies_against_the_canonical_form
    canonical = '{"a":"x/y","b":[1,2],"c":"é"}'
    signature = ProofAge::Webhook.sign(canonical, secret_key: SK, timestamp: NOW)
    assert verify(body: canonical, signature: signature)
    pretty = "{\n  \"a\": \"x\\/y\",\n  \"b\": [1, 2],\n  \"c\": \"\\u00e9\"\n}"
    assert verify(body: pretty, signature: signature)
    assert_refused("INVALID_SIGNATURE") { verify(body: pretty.sub("x", "z"), signature: signature) }
    assert_refused("INVALID_SIGNATURE") { verify(body: "not json", signature: signature) }
  end

  # --- keys ------------------------------------------------------------------------------

  def test_keys_fall_back_to_the_configuration_and_then_the_environment
    sig = ProofAge::Webhook.sign(BODY, secret_key: SK, timestamp: NOW)
    clean_env("PROOFAGE_API_KEY" => PK, "PROOFAGE_SECRET_KEY" => SK) do
      assert ProofAge::Webhook.verify_signature!(raw_body: BODY, signature: sig, timestamp: NOW.to_s, auth_client: PK, now: NOW)
    end
    clean_env("PROOFAGE_API_KEY" => "pk_env", "PROOFAGE_SECRET_KEY" => "sk_env") do
      ProofAge.configure do |c|
        c.api_key = PK
        c.secret_key = SK
      end
      assert ProofAge::Webhook.verify_signature!(raw_body: BODY, signature: sig, timestamp: NOW.to_s, auth_client: PK, now: NOW)
    end
  end

  # --- constant-time comparison ----------------------------------------------------------

  def test_the_pure_ruby_fallback_compares_correctly
    assert ProofAge::Webhook.fixed_time_compare("abc", "abc")
    assert ProofAge::Webhook.fixed_time_compare("", "")
    refute ProofAge::Webhook.fixed_time_compare("abc", "abd")
    refute ProofAge::Webhook.fixed_time_compare("abc", "abcd")
    refute ProofAge::Webhook.fixed_time_compare("abc", "")
    assert ProofAge::Webhook.fixed_time_compare("é".b, "é".b)
  end

  def test_the_backend_in_use_is_reported_and_secure_compare_agrees_with_the_fallback
    assert_includes %w[openssl ruby], ProofAge::Webhook.secure_compare_backend
    [["a", "a"], ["a", "b"], ["abc", "ab"], ["", ""]].each do |left, right|
      assert_equal ProofAge::Webhook.fixed_time_compare(left, right), ProofAge::Webhook.secure_compare(left, right)
    end
  end

  def test_without_openssl_secure_compare_verification_still_works
    OpenSSL.singleton_class.class_eval { alias_method :__proofage_saved_secure_compare, :secure_compare } if OpenSSL.respond_to?(:secure_compare)
    OpenSSL.singleton_class.send(:remove_method, :secure_compare) if OpenSSL.respond_to?(:secure_compare)
    assert_equal "ruby", ProofAge::Webhook.secure_compare_backend
    assert verify
    assert_refused("INVALID_SIGNATURE") { verify(signature: "0" * 64) }
  ensure
    if OpenSSL.singleton_class.method_defined?(:__proofage_saved_secure_compare)
      OpenSSL.singleton_class.class_eval do
        alias_method :secure_compare, :__proofage_saved_secure_compare
        remove_method :__proofage_saved_secure_compare
      end
    end
  end

  # --- verify!, verify_request!, parse ---------------------------------------------------

  def headers_for(body = BODY, timestamp: NOW, signature: nil, delivery: "del-1")
    {
      "HTTP_X_HMAC_SIGNATURE" => signature || ProofAge::Webhook.sign(body, secret_key: SK, timestamp: timestamp),
      "HTTP_X_TIMESTAMP" => timestamp.to_s, "HTTP_X_AUTH_CLIENT" => PK, "HTTP_X_PROOFAGE_WEBHOOK_DELIVERY_ID" => delivery
    }.compact
  end

  def verify!(body, headers, **options)
    ProofAge::Webhook.verify!(body, headers, api_key: PK, secret_key: SK, now: NOW, **options)
  end

  def test_verify_returns_a_typed_event_with_delivery_id_signature_and_raw_body
    env = headers_for
    event = verify!(BODY, env)
    assert_instance_of ProofAge::WebhookEvent, event
    assert_equal "0192a3b4", event.verification_id
    assert_equal "approved", event.status
    assert_equal "order-42", event.external_id
    assert_equal({"plan" => "pro"}, event.external_metadata)
    assert_nil event.reason
    assert_equal "2026-12-06T10:00:00+00:00", event.timestamp
    assert_instance_of String, event.timestamp, "timestamps stay Strings"
    assert_equal "del-1", event.delivery_id
    assert_equal env["HTTP_X_HMAC_SIGNATURE"], event.signature
    assert_equal BODY.b, event.raw_body
    assert event.status_updated?
    refute event.data_updated?
    assert_equal JSON.parse(BODY), event.to_h
  end

  def test_event_kinds_and_optional_blocks
    body = JSON.generate("verification_id" => "v", "event" => "data.updated", "status" => "approved", "changed_fields" => %w[first_name],
      "document" => {"type" => "passport", "fields" => {"first_name" => "X"}}, "reauth" => [], "duplicate_detected" => true, "duplicate_count" => 2,
      "duplicate_of" => {"verification_id" => "d", "external_id" => nil}, "fingerprint_signals" => {"ip_address" => "1.2.3.4"},
      "manual_moderation" => {"action" => "approve"}, "future" => "x", "timestamp" => "t")
    event = verify!(body, headers_for(body))
    assert event.data_updated?
    refute event.status_updated?
    assert_equal %w[first_name], event.changed_fields
    assert_equal "passport", event.document["type"]
    assert_equal [], event.reauth
    assert_equal [true, 2, "d"], [event.duplicate_detected, event.duplicate_count, event.duplicate_of["verification_id"]]
    assert_equal "1.2.3.4", event.fingerprint_signals["ip_address"]
    assert_equal "approve", event.manual_moderation["action"]
    assert_equal "x", event["future"]
    old = JSON.generate("verification_id" => "v", "status" => "declined", "reason" => "document.face.mismatch", "timestamp" => "t")
    legacy = verify!(old, headers_for(old))
    assert_equal "status.updated", legacy.event
    assert legacy.status_updated?, "a body without event means status.updated"
  end

  def test_an_event_without_the_event_key_is_status_updated
    event = ProofAge::Webhook.parse(JSON.generate("verification_id" => "v", "status" => "approved"))
    assert_equal ProofAge::WebhookEventKind::STATUS_UPDATED, event.event
    assert event.status_updated?
    refute event.data_updated?
  end

  def test_an_explicit_null_event_is_status_updated
    event = ProofAge::Webhook.parse('{"verification_id":"v","event":null,"status":"approved"}')
    assert_equal "status.updated", event.event
    assert event.status_updated?
    assert_equal "data.updated", ProofAge::Webhook.parse('{"event":"data.updated"}').event
    assert_equal "something.new", ProofAge::Webhook.parse('{"event":"something.new"}').event
  end

  def test_the_default_event_does_not_change_the_raw_data
    body = '{"verification_id":"v","status":"approved"}'
    event = ProofAge::Webhook.parse(body)
    assert_equal "status.updated", event.event
    assert_nil event["event"]
    refute event.to_h.key?("event")
    assert_equal({"verification_id" => "v", "status" => "approved"}, event.to_h)
    assert_equal body.b, event.raw_body
  end

  def test_header_lookup_accepts_rack_env_any_case_hash_and_an_object_with_brackets
    sig = ProofAge::Webhook.sign(BODY, secret_key: SK, timestamp: NOW)
    plain = {"X-HMAC-Signature" => sig, "x-timestamp" => NOW.to_s, "X-AUTH-CLIENT" => PK, "x-proofage-webhook-delivery-id" => "d9"}
    assert_equal "d9", verify!(BODY, plain).delivery_id
    lookup = Class.new do
      def initialize(env) = @env = env
      def [](name) = @env["HTTP_#{name.upcase.tr("-", "_")}"]
    end.new(headers_for)
    assert_equal "del-1", verify!(BODY, lookup).delivery_id
    arrays = {"x-hmac-signature" => [sig], "x-timestamp" => [NOW.to_s], "x-auth-client" => [PK]}
    assert verify!(BODY, arrays)
  end

  def test_two_differently_cased_copies_of_a_header_are_a_repeated_header
    env = headers_for.merge("X-Timestamp" => NOW.to_s)
    error = assert_raises(ProofAge::WebhookVerificationError) { verify!(BODY, env) }
    assert_equal "INVALID_SIGNATURE", error.code
  end

  def test_a_comma_joined_header_from_rack_is_refused
    env = headers_for
    env["HTTP_X_HMAC_SIGNATURE"] = "#{env["HTTP_X_HMAC_SIGNATURE"]}, #{env["HTTP_X_HMAC_SIGNATURE"]}"
    error = assert_raises(ProofAge::WebhookVerificationError) { verify!(BODY, env) }
    assert_equal "INVALID_SIGNATURE", error.code
  end

  def test_a_signed_body_that_is_not_an_object_is_invalid_payload_400
    ["", "   ", "[1]", "null", "123", '"str"', "{bad", "{\"a\":", "\xFF{}".b, "{\"a\":\"\xFF\"}".b].each do |body|
      error = assert_raises(ProofAge::WebhookVerificationError, body.inspect) { verify!(body, headers_for(body)) }
      assert_equal "INVALID_PAYLOAD", error.code, body.inspect
      assert_equal 400, error.http_status
    end
  end

  def test_parse_does_not_verify_and_tolerates_surrounding_whitespace
    event = ProofAge::Webhook.parse("  \n#{BODY}\n ")
    assert_equal "approved", event.status
    assert_nil event.delivery_id
    error = assert_raises(ProofAge::WebhookVerificationError) { ProofAge::Webhook.parse("") }
    assert_equal 400, error.http_status
  end

  def test_a_body_over_max_body_bytes_is_413_before_any_hashing
    big = "{\"a\":\"#{"x" * 100}\"}"
    error = assert_raises(ProofAge::WebhookVerificationError) { verify!(big, headers_for(big, signature: "bad"), max_body_bytes: 50) }
    assert_equal "PAYLOAD_TOO_LARGE", error.code
    assert_equal 413, error.http_status
    assert verify!(big, headers_for(big), max_body_bytes: big.bytesize)
    default_cap = "x" * (1024 * 1024 + 1)
    assert_raises(ProofAge::WebhookVerificationError) { verify!(default_cap, headers_for(default_cap)) }
  end

  def test_verify_request_reads_a_rack_request_with_a_cap
    require "rack"
    env = Rack::MockRequest.env_for("/hook", method: "POST", input: BODY).merge(headers_for)
    request = Rack::Request.new(env)
    event = ProofAge::Webhook.verify_request!(request, api_key: PK, secret_key: SK, now: NOW)
    assert_equal "approved", event.status

    big = Rack::MockRequest.env_for("/hook", method: "POST", input: "x" * 100).merge(headers_for("x" * 100))
    error = assert_raises(ProofAge::WebhookVerificationError) do
      ProofAge::Webhook.verify_request!(Rack::Request.new(big), api_key: PK, secret_key: SK, now: NOW, max_body_bytes: 10)
    end
    assert_equal 413, error.http_status
  end

  def test_verify_request_uses_raw_post_when_the_request_has_it
    request = Struct.new(:env, :raw_post).new(headers_for, BODY)
    assert_equal "approved", ProofAge::Webhook.verify_request!(request, api_key: PK, secret_key: SK, now: NOW).status
    big = Struct.new(:env, :raw_post).new(headers_for, "x" * 100)
    assert_raises(ProofAge::WebhookVerificationError) { ProofAge::Webhook.verify_request!(big, api_key: PK, secret_key: SK, now: NOW, max_body_bytes: 10) }
  end

  def test_sign_is_the_hex_hmac_of_timestamp_dot_body
    assert_equal OpenSSL::HMAC.hexdigest("SHA256", SK, "#{NOW}.#{BODY}"), ProofAge::Webhook.sign(BODY, secret_key: SK, timestamp: NOW)
    assert_equal OpenSSL::HMAC.hexdigest("SHA256", SK, "#{NOW}."), ProofAge::Webhook.sign("", secret_key: SK, timestamp: NOW)
  end

  # --- the canonical fallback is skipped for large bodies ----------------------------------------

  def big_pretty_body(items)
    "[\n" + Array.new(items) { "  1" }.join(",\n") + "\n]"
  end

  def test_a_body_over_128_kib_is_verified_against_its_raw_bytes_only
    small = big_pretty_body(100)
    compact = small.gsub(/\s+/, "")
    assert verify(body: small, signature: ProofAge::Webhook.sign(compact, secret_key: SK, timestamp: NOW)), "small: the canonical form matches"

    big = big_pretty_body(60_000)
    assert_operator big.bytesize, :>, ProofAge::Webhook::CANONICAL_FALLBACK_MAX_BYTES
    canonical_signature = ProofAge::Webhook.sign(big.gsub(/\s+/, ""), secret_key: SK, timestamp: NOW)
    assert_refused("INVALID_SIGNATURE") { verify(body: big, signature: canonical_signature) }
    assert verify(body: big, signature: ProofAge::Webhook.sign(big, secret_key: SK, timestamp: NOW)), "the raw bytes still verify"
  end

  def test_a_forged_1_mib_body_is_refused_quickly_without_running_the_scanner
    body = "[" + (["1"] * 500_000).join(", ") + "]"
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_refused("INVALID_SIGNATURE") { verify(body: body, signature: "0" * 64) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.3
  end

  # --- rack.input that an upstream middleware already read ---------------------------------------

  def test_an_input_that_was_already_read_is_rewound_before_reading
    input = StringIO.new(BODY)
    input.read # a body parser upstream left it at the end
    env = {"CONTENT_LENGTH" => BODY.bytesize.to_s, "rack.input" => input}
    assert_equal BODY, ProofAge::Webhook.read_rack_body(env, 1024)
    assert_equal BODY, input.read, "and rewound after, as before"

    app_env = headers_for.merge("rack.input" => StringIO.new(BODY).tap(&:read), "CONTENT_LENGTH" => BODY.bytesize.to_s)
    status, = ProofAge::WebhookApp.new(api_key: PK, secret_key: SK, tolerance: 10**9) {}.call(app_env)
    assert_equal 200, status
  end

  def test_an_input_that_cannot_rewind_is_read_as_it_is
    plain = Class.new do
      def initialize(data) = @io = StringIO.new(data)

      def read(*args) = @io.read(*args)
    end
    assert_equal BODY, ProofAge::Webhook.read_rack_body({"rack.input" => plain.new(BODY)}, 1024)
    failing = Class.new(plain) { def rewind = raise(Errno::ESPIPE) }
    assert_equal BODY, ProofAge::Webhook.read_rack_body({"rack.input" => failing.new(BODY)}, 1024)
  end
end
