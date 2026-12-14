# frozen_string_literal: true

require "test_helper"

class TransportTest < Minitest::Test
  OK_OBJECT = {"id" => "ws_1", "name" => "x"}.freeze

  def setup
    @clock = FakeClock.new
  end

  def client(adapter, **options)
    build_client(adapter, clock: @clock, **options)
  end

  def connect_error
    ProofAge::HTTP::ConnectError.new("refused")
  end

  def timeout_error
    ProofAge::HTTP::TimeoutError.new("slow")
  end

  def io_error
    ProofAge::HTTP::Error.new("reset")
  end

  # --- signing of what is sent -----------------------------------------------------------

  def expected_signature(request)
    target = request.url.sub(%r{\Ahttps?://[^/]+}, "")
    canonical = "#{request.headers["X-Timestamp"]}.#{request.verb}#{target}#{request.body}"
    OpenSSL::HMAC.hexdigest("SHA256", SECRET, canonical)
  end

  def test_every_attempt_is_signed_over_the_bytes_sent
    adapter = FakeAdapter.new(response(200, OK_OBJECT)) { response(200, OK_OBJECT) }
    c = client(adapter)
    c.workspace.get
    c.verifications.list(status: %w[approved declined], external_id: "a b+c/é")
    adapter.requests.each do |request|
      assert_equal expected_signature(request), request.headers["X-HMAC-Signature"]
      assert_equal API_KEY, request.headers["X-API-Key"]
    end
    assert_equal "https://api.proofage.net/v1/verifications?external_id=a%20b%2Bc%2F%C3%A9&status=approved%2Cdeclined",
      adapter.requests.last.url
  end

  def test_the_secret_never_appears_in_a_header
    adapter = FakeAdapter.new(response(200, OK_OBJECT))
    client(adapter).workspace.get
    adapter.requests.first.headers.each_value { |value| refute_includes value, SECRET }
  end

  def test_identification_headers_on_every_attempt
    adapter = FakeAdapter.new(response(500, {}), response(200, OK_OBJECT))
    client(adapter, sdk_tokens: ["shopify-app/1.4.0", "RUBY/9"]).workspace.get
    adapter.requests.each do |request|
      assert_equal "shopify-app/1.4.0 ruby/#{ProofAge::VERSION}", request.headers["X-ProofAge-Sdk"]
      assert_match %r{\AProofAge-Ruby/#{Regexp.escape(ProofAge::VERSION)} \(Ruby [\w.+-]+; [\w.+-]+\)\z}o, request.headers["User-Agent"]
      assert_equal "application/json", request.headers["Accept"]
    end
  end

  def test_a_custom_user_agent_replaces_the_default_but_not_the_sdk_header
    adapter = FakeAdapter.new(response(200, OK_OBJECT))
    client(adapter, user_agent: "my-app/1.0").workspace.get
    assert_equal "my-app/1.0", adapter.requests.first.headers["User-Agent"]
    assert_equal "ruby/#{ProofAge::VERSION}", adapter.requests.first.headers["X-ProofAge-Sdk"]
  end

  def test_timeouts_are_the_open_timeout_capped_at_ten_and_the_read_and_write_timeout
    adapter = FakeAdapter.new(response(200, OK_OBJECT), response(200, OK_OBJECT))
    client(adapter, timeout: 30).workspace.get
    client(adapter, timeout: 4).workspace.get
    long, short = adapter.requests
    assert_equal [10.0, 30.0, 30.0], [long.open_timeout, long.read_timeout, long.write_timeout]
    assert_equal [4.0, 4.0, 4.0], [short.open_timeout, short.read_timeout, short.write_timeout]
  end

  # --- retries ---------------------------------------------------------------------------

  def test_get_is_retried_on_408_429_and_5xx_with_linear_backoff
    adapter = FakeAdapter.new(response(500, {}), response(408, {}), response(200, OK_OBJECT))
    client(adapter).workspace.get
    assert_equal 3, adapter.requests.size
    assert_equal [1.0, 2.0], @clock.sleeps
  end

  def test_get_is_retried_on_transport_errors_and_timeouts
    [connect_error, timeout_error, io_error].each do |error|
      adapter = FakeAdapter.new(error, response(200, OK_OBJECT))
      client(adapter).workspace.get
      assert_equal 2, adapter.requests.size, error.class.to_s
    end
  end

  def test_get_is_not_retried_on_other_4xx
    [400, 401, 403, 404, 422].each do |status|
      adapter = FakeAdapter.new(response(status, {"message" => "no"}))
      assert_raises(ProofAge::APIError) { client(adapter).workspace.get }
      assert_equal 1, adapter.requests.size, status.to_s
    end
  end

  def test_the_attempts_run_out_and_the_last_error_is_raised
    adapter = FakeAdapter.new(response(500, {}), response(502, {}), response(503, {"error" => {"code" => "X", "message" => "down"}}))
    error = assert_raises(ProofAge::ServerError) { client(adapter).workspace.get }
    assert_equal 503, error.status
    assert_equal "X", error.code
    assert_equal 3, adapter.requests.size
  end

  def test_retry_attempts_one_means_no_retries
    adapter = FakeAdapter.new(response(500, {}))
    assert_raises(ProofAge::ServerError) { client(adapter, retry_attempts: 1).workspace.get }
    assert_equal 1, adapter.requests.size
  end

  def test_a_create_is_retried_on_5xx_and_timeouts_with_one_idempotency_key
    adapter = FakeAdapter.new(response(500, {}), timeout_error, response(201, verification_json.merge("url" => "https://idv/x")))
    created = client(adapter).verifications.create(external_id: "o")
    assert_equal "https://idv/x", created.url
    keys = adapter.requests.map { |r| r.headers["Idempotency-Key"] }
    assert_equal 3, keys.size
    assert_equal 1, keys.uniq.size, "one key on every attempt"
    assert_match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/, keys.first)
    sigs = adapter.requests.map { |r| r.headers["X-HMAC-Signature"] }
    assert_equal 3, sigs.uniq.size, "a fresh timestamp and signature per attempt"
    assert_equal 3, adapter.timestamps.uniq.size
  end

  def test_a_create_is_not_retried_on_other_4xx
    adapter = FakeAdapter.new(response(422, {"message" => "bad", "errors" => {"external_id" => ["too long"]}}))
    error = assert_raises(ProofAge::ValidationError) { client(adapter).verifications.create(external_id: "o") }
    assert_equal({"external_id" => ["too long"]}, error.validation_errors)
    assert_equal 1, adapter.requests.size
  end

  def test_an_explicit_idempotency_key_is_sent_as_given
    adapter = FakeAdapter.new(response(201, verification_json))
    client(adapter).verifications.create(external_id: "o", idempotency_key: "order-42")
    assert_equal "order-42", adapter.requests.first.headers["Idempotency-Key"]
  end

  def test_a_bad_idempotency_key_is_refused_before_sending
    adapter = FakeAdapter.new
    c = client(adapter)
    ["", "a b", "é", "x" * 256, "line\nbreak"].each do |key|
      assert_raises(ArgumentError, key.inspect) { c.verifications.create(idempotency_key: key) }
    end
    assert_empty adapter.requests
  end

  def test_idempotency_key_in_progress_waits_for_retry_after_on_a_keyed_call
    busy = response(409, {"error" => {"code" => "IDEMPOTENCY_KEY_IN_PROGRESS", "message" => "wait"}}, "retry-after" => "3")
    adapter = FakeAdapter.new(busy, response(201, verification_json))
    client(adapter).verifications.create(external_id: "o")
    assert_equal [3.0], @clock.sleeps
    assert_equal 2, adapter.requests.size
  end

  def test_idempotency_key_in_progress_without_retry_after_uses_the_backoff_and_a_long_one_raises
    busy = response(409, {"error" => {"code" => "IDEMPOTENCY_KEY_IN_PROGRESS", "message" => "wait"}})
    adapter = FakeAdapter.new(busy, response(201, verification_json))
    client(adapter).verifications.create
    assert_equal [1.0], @clock.sleeps

    slow = response(409, {"error" => {"code" => "IDEMPOTENCY_KEY_IN_PROGRESS"}}, "retry-after" => "61")
    adapter = FakeAdapter.new(slow)
    error = assert_raises(ProofAge::ConflictError) { client(adapter).verifications.create }
    assert_equal 61.0, error.retry_after
    assert_equal 1, adapter.requests.size
  end

  def test_a_409_on_an_unkeyed_call_is_never_retried
    adapter = FakeAdapter.new(response(409, {"error" => {"code" => "VERIFICATION_PROCESSING"}}, "retry-after" => "3"))
    error = assert_raises(ProofAge::ConflictError) do
      client(adapter).verifications.erase_personal_data("v1", reason_code: "other", reason: "x")
    end
    assert_equal "VERIFICATION_PROCESSING", error.code
    assert_equal 1, adapter.requests.size
  end

  def test_other_posts_and_deletes_are_retried_only_on_429_and_never_sent_errors
    # 429 and a connection that never opened: retried.
    adapter = FakeAdapter.new(response(429, {"error" => {"code" => "RATE_LIMIT"}}), connect_error, response(200, ""))
    assert_nil client(adapter).verifications.submit("v1")
    assert_equal 3, adapter.requests.size

    adapter = FakeAdapter.new(connect_error, response(204, nil))
    assert_nil client(adapter).webhook_subscriptions.delete("whs_1")
    assert_equal 2, adapter.requests.size
  end

  def test_other_posts_and_deletes_are_not_retried_on_5xx_timeouts_or_dropped_connections
    [response(500, {}), response(503, {}), timeout_error, io_error].each do |first|
      adapter = FakeAdapter.new(first, response(200, ""))
      assert_raises(ProofAge::TransportError, ProofAge::APIError) { client(adapter).verifications.submit("v1") }
      assert_equal 1, adapter.requests.size, first.class.to_s
    end
    adapter = FakeAdapter.new(response(500, {}), response(204, nil))
    assert_raises(ProofAge::ServerError) { client(adapter).webhook_subscriptions.delete("whs_1") }
    assert_equal 1, adapter.requests.size
  end

  def test_set_test_outcome_is_never_retried_on_a_5xx
    adapter = FakeAdapter.new(response(500, {}), response(200, verification_json))
    assert_raises(ProofAge::ServerError) { client(adapter).verifications.set_test_outcome("v1", status: "approved") }
    assert_equal 1, adapter.requests.size
  end

  def test_transport_errors_map_to_public_errors_with_the_adapter_error_as_cause
    {connect_error => ProofAge::TransportError, io_error => ProofAge::TransportError, timeout_error => ProofAge::TimeoutError}.each do |failure, klass|
      adapter = FakeAdapter.new(failure)
      error = assert_raises(klass) { client(adapter, retry_attempts: 1).workspace.get }
      assert_same failure, error.cause
      assert_includes error.message, "GET /v1/workspace"
    end
    assert_operator ProofAge::TimeoutError, :<, ProofAge::TransportError
  end

  # --- 429 -------------------------------------------------------------------------------

  def test_429_waits_for_retry_after_seconds
    adapter = FakeAdapter.new(response(429, {"error" => {"code" => "RATE_LIMIT"}}, "retry-after" => "7"), response(200, OK_OBJECT))
    client(adapter).workspace.get
    assert_equal [7.0], @clock.sleeps
  end

  def test_429_waits_for_an_http_date_retry_after
    date = (@clock.call + 12).httpdate
    adapter = FakeAdapter.new(response(429, {}, "retry-after" => date), response(200, OK_OBJECT))
    client(adapter).workspace.get
    assert_in_delta 12.0, @clock.sleeps.first, 0.001
  end

  def test_429_with_a_retry_after_over_sixty_seconds_raises_at_once
    adapter = FakeAdapter.new(response(429, {"error" => {"code" => "RATE_LIMIT"}}, "retry-after" => "61"), response(200, OK_OBJECT))
    error = assert_raises(ProofAge::RateLimitError) { client(adapter).workspace.get }
    assert_equal 61.0, error.retry_after
    assert_equal 1, adapter.requests.size
  end

  def test_429_without_retry_after_retries_rate_limit_or_no_code_but_never_reauth_rate_limited
    adapter = FakeAdapter.new(response(429, {"error" => {"code" => "RATE_LIMIT"}}), response(429, {"message" => "slow"}), response(200, OK_OBJECT))
    client(adapter).workspace.get
    assert_equal 3, adapter.requests.size

    adapter = FakeAdapter.new(response(429, {"error" => {"code" => "REAUTH_RATE_LIMITED"}}), response(200, OK_OBJECT))
    error = assert_raises(ProofAge::RateLimitError) { client(adapter).verifications.create(reference_verification_id: "x") }
    assert_equal "REAUTH_RATE_LIMITED", error.code
    assert_equal 1, adapter.requests.size
  end

  def rate_limited(retry_after = nil)
    response(429, {"error" => {"code" => "RATE_LIMIT"}}, retry_after ? {"retry-after" => retry_after.to_s} : {})
  end

  def test_the_cap_defaults_to_60_seconds
    assert_equal 60.0, ProofAge::Client::DEFAULT_RETRY_AFTER_CAP
    adapter = FakeAdapter.new(rate_limited(60), response(200, OK_OBJECT))
    client(adapter).workspace.get
    assert_equal [60.0], @clock.sleeps
    adapter = FakeAdapter.new(rate_limited(61), response(200, OK_OBJECT))
    assert_raises(ProofAge::RateLimitError) { client(adapter).workspace.get }
  end

  def test_cap_validation
    [-1, Float::NAN, Float::INFINITY, "60", nil.to_a, Complex(1, 1)].each do |bad|
      assert_raises(ProofAge::ConfigurationError, bad.inspect) { client(FakeAdapter.new, retry_after_cap: bad) }
    end
    [0, 5, 2.5].each { |ok| client(FakeAdapter.new, retry_after_cap: ok) }
  end

  def test_the_cap_is_read_from_the_environment
    with_env("PROOFAGE_RETRY_AFTER_CAP" => "5") do
      adapter = FakeAdapter.new(rate_limited(10))
      error = assert_raises(ProofAge::RateLimitError) { client(adapter).workspace.get }
      assert_equal 10.0, error.retry_after
      adapter = FakeAdapter.new(rate_limited(10), response(200, OK_OBJECT))
      client(adapter, retry_after_cap: 20).workspace.get
      assert_equal [10.0], @clock.sleeps
    end
    ["soon", "-3", "NaN", "Infinity", "2.5", "1e2", "0x10"].each do |bad|
      with_env("PROOFAGE_RETRY_AFTER_CAP" => bad) do
        assert_raises(ProofAge::ConfigurationError, bad) { client(FakeAdapter.new) }
      end
    end
  end

  def test_a_lower_cap_raises_a_429_sooner
    adapter = FakeAdapter.new(rate_limited(10), response(200, OK_OBJECT))
    error = assert_raises(ProofAge::RateLimitError) { client(adapter, retry_after_cap: 5).workspace.get }
    assert_equal 10.0, error.retry_after
    assert_equal 1, adapter.requests.size
    assert_empty @clock.sleeps
  end

  def test_the_cap_also_bounds_a_key_in_progress
    slow = response(409, {"error" => {"code" => "IDEMPOTENCY_KEY_IN_PROGRESS"}}, "retry-after" => "61")
    adapter = FakeAdapter.new(slow, response(201, verification_json))
    error = assert_raises(ProofAge::ConflictError) { client(adapter).verifications.create }
    assert_equal 61.0, error.retry_after
    assert_equal 1, adapter.requests.size
    short = response(409, {"error" => {"code" => "IDEMPOTENCY_KEY_IN_PROGRESS"}}, "retry-after" => "6")
    adapter = FakeAdapter.new(short, response(201, verification_json))
    assert_raises(ProofAge::ConflictError) { client(adapter, retry_after_cap: 5).verifications.create }
    assert_equal 1, adapter.requests.size
  end

  def test_a_cap_of_zero_never_waits
    adapter = FakeAdapter.new(rate_limited(1), response(200, OK_OBJECT))
    assert_raises(ProofAge::RateLimitError) { client(adapter, retry_after_cap: 0).workspace.get }
    assert_equal 1, adapter.requests.size
    assert_empty @clock.sleeps
  end

  def test_a_429_without_retry_after_is_retried_with_backoff_whatever_its_code_but_reauth_rate_limited
    odd = response(429, {"error" => {"code" => "SOMETHING_ELSE"}})
    [[:workspace, :get], [:verifications, :submit]].each do |resource, method|
      adapter = FakeAdapter.new(odd, response(200, OK_OBJECT))
      args = (method == :submit) ? ["v1"] : []
      client(adapter).public_send(resource).public_send(method, *args)
      assert_equal 2, adapter.requests.size, "#{resource}.#{method}"
    end
  end

  def test_reauth_rate_limited_is_raised_at_once_without_a_wait_even_with_retry_after
    answer = response(429, {"error" => {"code" => "REAUTH_RATE_LIMITED"}}, "retry-after" => "3")
    adapter = FakeAdapter.new(answer, response(200, OK_OBJECT))
    error = assert_raises(ProofAge::RateLimitError) { client(adapter).workspace.get }
    assert_nil error.retry_after
    assert_equal 1, adapter.requests.size
  end

  # --- clock skew and replays ------------------------------------------------------------

  def skew_answer(ahead: 600)
    response(401, {"error" => {"code" => "TIMESTAMP_OUT_OF_RANGE"}}, "date" => (@clock.call + ahead).httpdate)
  end

  def test_an_uncounted_replay_resend_does_not_use_up_an_attempt
    replayed = response(401, {"error" => {"code" => "REPLAYED_REQUEST"}})
    busy = rate_limited(1)
    adapter = FakeAdapter.new(replayed, busy, busy, response(200))
    client(adapter).verifications.submit("v1")
    assert_equal 4, adapter.requests.size, "one uncounted resend plus the default 3 attempts"
  end

  def test_an_uncounted_clock_skew_resend_does_not_use_up_an_attempt
    busy = rate_limited(1)
    adapter = FakeAdapter.new(skew_answer, busy, busy, response(200, OK_OBJECT))
    client(adapter).workspace.get
    assert_equal 4, adapter.requests.size, "one uncounted resend plus the default 3 attempts"
  end

  def test_both_uncounted_resends_together_leave_the_attempts_whole
    replayed = response(401, {"error" => {"code" => "REPLAYED_REQUEST"}})
    busy = rate_limited(1)
    adapter = FakeAdapter.new(replayed, skew_answer, busy, busy, response(200))
    client(adapter).verifications.submit("v1")
    assert_equal 5, adapter.requests.size
  end

  def test_clock_skew_is_learned_from_the_date_header_resent_once_and_reused
    adapter = FakeAdapter.new(skew_answer, response(200, OK_OBJECT), response(200, OK_OBJECT))
    c = client(adapter, retry_attempts: 1)
    c.workspace.get
    c.workspace.get
    first, second, third = adapter.timestamps
    assert_equal 1_800_000_000, first
    assert_in_delta first + 600, second, 1
    assert_in_delta first + 600, third, 1
  end

  def test_a_second_skew_refusal_is_raised
    adapter = FakeAdapter.new(skew_answer, skew_answer)
    assert_raises(ProofAge::AuthenticationError) { client(adapter).workspace.get }
    assert_equal 2, adapter.requests.size
  end

  def test_skew_without_a_parseable_date_is_raised_at_once
    no_date = response(401, {"error" => {"code" => "TIMESTAMP_OUT_OF_RANGE"}})
    bad_date = response(401, {"error" => {"code" => "TIMESTAMP_OUT_OF_RANGE"}}, "date" => "tomorrow-ish")
    [no_date, bad_date].each do |answer|
      adapter = FakeAdapter.new(answer)
      assert_raises(ProofAge::AuthenticationError) { client(adapter).workspace.get }
      assert_equal 1, adapter.requests.size
    end
  end

  def test_skew_is_learned_on_downloads_too
    adapter = FakeAdapter.new(skew_answer, response(200, "BYTES", {"content-type" => "image/jpeg"}))
    assert_equal "BYTES", client(adapter).verifications.download_media("v1", "m1")
    assert_in_delta adapter.timestamps.first + 600, adapter.timestamps.last, 1
  end

  def replayed
    response(401, {"error" => {"code" => "REPLAYED_REQUEST"}})
  end

  def test_a_replayed_post_is_resent_once_in_a_new_second_outside_the_attempt_budget
    adapter = FakeAdapter.new(replayed, response(200, ""))
    assert_nil client(adapter, retry_attempts: 1).verifications.submit("v1")
    assert_equal 2, adapter.requests.size
    first, second = adapter.timestamps
    assert_operator second, :>, first, "the resend signs in a later second"
  end

  def test_a_second_replay_refusal_is_raised_and_a_get_is_never_resent
    adapter = FakeAdapter.new(replayed, replayed)
    assert_raises(ProofAge::AuthenticationError) { client(adapter, retry_attempts: 1).verifications.submit("v1") }
    assert_equal 2, adapter.requests.size

    adapter = FakeAdapter.new(replayed, response(200, OK_OBJECT))
    assert_raises(ProofAge::AuthenticationError) { client(adapter).workspace.get }
    assert_equal 1, adapter.requests.size
  end

  def test_every_re_attempt_of_a_non_get_waits_for_a_new_second
    adapter = FakeAdapter.new(response(429, {"error" => {"code" => "RATE_LIMIT"}}, "retry-after" => "0"), response(200, ""))
    client(adapter).verifications.submit("v1")
    first, second = adapter.timestamps
    assert_operator second, :>, first
    assert_operator @clock.sleeps.sum, :>, 0
  end

  def test_a_frozen_clock_does_not_loop_forever
    frozen = ->(*) { Time.at(1_800_000_000) }
    adapter = FakeAdapter.new(replayed, response(200, ""))
    sleeps = []
    c = ProofAge::Client.new(api_key: API_KEY, secret_key: SECRET, adapter: adapter, clock: frozen, sleeper: ->(s) { sleeps << s })
    c.verifications.submit("v1")
    assert_equal 2, adapter.requests.size
    assert_equal 1, sleeps.size, "one wait, then the frozen clock is recognised"
  end

  # --- answers ---------------------------------------------------------------------------

  def test_the_four_error_body_shapes
    shapes = {
      response(404, {"error" => {"code" => "MEDIA_NOT_FOUND", "message" => "gone", "extra" => 1}}) => ["MEDIA_NOT_FOUND", "gone", {"code" => "MEDIA_NOT_FOUND", "message" => "gone", "extra" => 1}, nil],
      response(402, {"code" => "PAYMENT_METHOD_REQUIRED", "message" => "pay", "trial_active" => false}) => ["PAYMENT_METHOD_REQUIRED", "pay", {"code" => "PAYMENT_METHOD_REQUIRED", "message" => "pay", "trial_active" => false}, nil],
      response(422, {"message" => "invalid", "errors" => {"url" => ["bad", "worse"]}}) => [nil, "invalid", {"message" => "invalid"}, {"url" => ["bad", "worse"]}],
      response(403, {"message" => "not yours"}) => [nil, "not yours", {"message" => "not yours"}, nil]
    }
    shapes.each do |answer, (code, message, data, fields)|
      error = assert_raises(ProofAge::APIError) { client(FakeAdapter.new(answer)).workspace.get }
      code.nil? ? assert_nil(error.code) : assert_equal(code, error.code)
      assert_equal message, error.api_message
      assert_equal data, error.error_data
      fields.nil? ? assert_nil(error.validation_errors) : assert_equal(fields, error.validation_errors)
      assert_includes error.message, "GET /v1/workspace"
      assert_includes error.message, "HTTP #{error.status}"
      assert_includes error.message, code if code
    end
  end

  def test_each_status_maps_to_its_class
    {
      401 => ProofAge::AuthenticationError, 402 => ProofAge::PaymentRequiredError, 403 => ProofAge::PermissionDeniedError,
      404 => ProofAge::NotFoundError, 409 => ProofAge::ConflictError, 422 => ProofAge::ValidationError,
      429 => ProofAge::RateLimitError, 500 => ProofAge::ServerError, 503 => ProofAge::ServerError, 400 => ProofAge::BadRequestError,
      418 => ProofAge::APIError
    }.each do |status, klass|
      error = assert_raises(ProofAge::APIError) { client(FakeAdapter.new(response(status, {})), retry_attempts: 1).workspace.get }
      assert_instance_of klass, error, status.to_s
      assert_equal status, error.status
      assert_equal "GET", error.http_method
      assert_equal "/v1/workspace", error.path
    end
  end

  def test_an_error_without_a_json_body_keeps_a_snippet_and_the_raw_body
    long = "x" * 500
    error = assert_raises(ProofAge::ServerError) do
      client(FakeAdapter.new(response(502, long, "content-type" => "text/html")), retry_attempts: 1).workspace.get
    end
    assert_equal long, error.response_body
    assert_includes error.api_message, "HTTP 502: #{"x" * 200}..."
    refute_includes error.api_message, "x" * 201
  end

  def test_a_non_json_200_is_an_unexpected_response_that_names_base_url
    html = response(200, "<html>hi</html>", "content-type" => "text/html")
    error = assert_raises(ProofAge::UnexpectedResponseError) { client(FakeAdapter.new(html)).workspace.get }
    assert_includes error.message, "base_url"
    assert_includes error.message, "text/html"
    assert_kind_of ProofAge::APIError, error
  end

  def test_an_empty_200_where_an_object_is_promised_is_unexpected_but_not_where_none_is
    assert_raises(ProofAge::UnexpectedResponseError) { client(FakeAdapter.new(response(200, ""))).workspace.get }
    assert_nil client(FakeAdapter.new(response(200, ""))).verifications.submit("v1")
    assert_raises(ProofAge::UnexpectedResponseError) { client(FakeAdapter.new(response(200, "[1]"))).workspace.get }
  end

  def test_a_non_empty_non_json_body_where_none_is_expected_is_still_unexpected
    assert_raises(ProofAge::UnexpectedResponseError) { client(FakeAdapter.new(response(200, "oops"))).verifications.submit("v1") }
  end

  def test_a_redirect_is_never_followed_and_is_unexpected
    redirect = response(302, "", "location" => "https://evil.example/")
    adapter = FakeAdapter.new(redirect)
    error = assert_raises(ProofAge::UnexpectedResponseError) { client(adapter).verifications.create }
    assert_equal 302, error.status
    assert_includes error.message, "redirect"
    assert_includes error.message, "https://evil.example/"
    assert_equal 1, adapter.requests.size
  end

  def test_an_oversized_body_is_refused
    big = ProofAge::HTTP::Response.new(status: 200, headers: {}, body: "x".b * (32 * 1024 * 1024 + 1))
    error = assert_raises(ProofAge::UnexpectedResponseError) { client(FakeAdapter.new(big)).workspace.get }
    assert_includes error.message, "32 MiB"
    error = assert_raises(ProofAge::UnexpectedResponseError) do
      client(FakeAdapter.new(ProofAge::HTTP::BodyTooLarge.new("big"))).workspace.get
    end
    assert_kind_of ProofAge::HTTP::BodyTooLarge, error.cause
  end

  def test_a_download_error_body_over_one_mib_is_refused_and_the_cap_is_passed_to_the_adapter
    adapter = FakeAdapter.new(ProofAge::HTTP::BodyTooLarge.new("big"))
    assert_raises(ProofAge::UnexpectedResponseError) { client(adapter).verifications.download_media("v1", "m1") }
    assert_equal 1024 * 1024, adapter.requests.first.max_body_bytes
    json_adapter = FakeAdapter.new(response(200, OK_OBJECT))
    client(json_adapter).workspace.get
    assert_equal 32 * 1024 * 1024, json_adapter.requests.first.max_body_bytes
  end

  # --- downloads -------------------------------------------------------------------------

  def test_a_download_is_never_retried_on_a_status
    [response(500, {}), response(429, {"error" => {"code" => "RATE_LIMIT"}}, "retry-after" => "2"), response(404, {"error" => {"code" => "MEDIA_NOT_FOUND"}})].each do |answer|
      adapter = FakeAdapter.new(answer, response(200, "BYTES"))
      assert_raises(ProofAge::APIError) { client(adapter).verifications.download_media("v1", "m1") }
      assert_equal 1, adapter.requests.size
    end
    adapter = FakeAdapter.new(response(429, {}, "retry-after" => "2"))
    error = assert_raises(ProofAge::RateLimitError) { client(adapter).verifications.download_media("v1", "m1") }
    assert_equal 2.0, error.retry_after
  end

  def test_a_download_asks_for_json_errors_and_streams_chunks_to_a_block
    adapter = FakeAdapter.new(response(200, "BYTES".b, {"content-type" => "image/jpeg"}))
    chunks = []
    result = client(adapter).verifications.download_media("v1", "m1") { |chunk| chunks << chunk }
    assert_nil result
    assert_equal ["BYTES"], chunks
    request = adapter.requests.first
    assert_equal "application/json, */*;q=0.8", request.headers["Accept"]
    assert_equal "https://api.proofage.net/v1/verifications/v1/media/m1", request.url
  end

  def test_a_failure_while_the_download_stream_is_read_is_the_network_kind_with_its_cause
    reset = ProofAge::HTTP::Error.new("connection reset")
    adapter = ->(_request, &block) {
      block.call("part")
      raise reset
    }
    chunks = []
    error = assert_raises(ProofAge::TransportError) { client(adapter).verifications.download_media("v1", "m1") { |c| chunks << c } }
    assert_equal ["part"], chunks
    assert_same reset, error.cause
    slow = ProofAge::HTTP::TimeoutError.new("slow")
    adapter = ->(_request, &block) {
      block.call("part")
      raise slow
    }
    error = assert_raises(ProofAge::TimeoutError) { client(adapter).verifications.download_media("v1", "m1") { |_c| nil } }
    assert_same slow, error.cause
  end

  def test_an_exception_raised_by_the_callers_block_is_not_wrapped
    adapter = ->(_request, &block) { block.call("part") && response(200) }
    error = assert_raises(ArgumentError) do
      client(adapter).verifications.download_media("v1", "m1") { |_chunk| raise ArgumentError, "mine" }
    end
    assert_equal "mine", error.message
  end

  def test_a_connection_dropped_mid_body_by_a_real_server_is_the_network_kind
    require "socket"
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      socket = server.accept
      while (line = socket.gets) && line != "\r\n"; end
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: 100\r\n\r\nabc")
      socket.close
    end
    c = ProofAge::Client.new(api_key: "pk", secret_key: "sk", base_url: "http://127.0.0.1:#{server.addr[1]}", retry_attempts: 1)
    chunks = []
    error = assert_raises(ProofAge::TransportError) { c.verifications.download_media("v1", "m1") { |chunk| chunks << chunk } }
    assert_equal "abc", chunks.join
    refute_nil error.cause
  ensure
    thread&.join(5)
    server&.close
    c&.close
  end

  def test_a_download_transport_error_is_not_retried
    adapter = FakeAdapter.new(connect_error, response(200, "BYTES"))
    assert_raises(ProofAge::TransportError) { client(adapter).verifications.download_media("v1", "m1") }
    assert_equal 1, adapter.requests.size
    adapter = FakeAdapter.new(timeout_error)
    assert_raises(ProofAge::TimeoutError) { client(adapter).verifications.download_media("v1", "m1") }
  end

  # --- threads ---------------------------------------------------------------------------

  def test_fifty_threads_share_one_client_while_the_offset_is_learned
    skew_date = (Time.at(1_800_000_000) + 600).httpdate
    adapter = FakeAdapter.new do |request|
      if request.headers["X-Timestamp"].to_i < 1_800_000_300
        response(401, {"error" => {"code" => "TIMESTAMP_OUT_OF_RANGE"}}, "date" => skew_date)
      else
        response(200, OK_OBJECT)
      end
    end
    c = client(adapter)
    results = Array.new(50) { Thread.new { c.workspace.get.id } }.map(&:value)
    assert_equal ["ws_1"], results.uniq
    assert_equal 50, results.size
  end

  # --- Client#request --------------------------------------------------------------------

  def test_request_sends_any_signed_json_call
    adapter = FakeAdapter.new(response(200, {"ok" => true}), response(200, ""), response(201, {"a" => 1}))
    c = client(adapter)
    assert_equal({"ok" => true}, c.request(:get, "verifications", query: {"status" => "approved", "x" => nil}))
    assert_nil c.request("GET", "/workspace")
    assert_equal({"a" => 1}, c.request(:post, "verifications", body: {external_id: "x"}, idempotency_key: "k1"))
    get, _, post = adapter.requests
    assert_equal "https://api.proofage.net/v1/verifications?status=approved", get.url
    assert_equal '{"external_id":"x"}', post.body
    assert_equal "k1", post.headers["Idempotency-Key"]
    adapter.requests.each { |r| assert_equal expected_signature(r), r.headers["X-HMAC-Signature"] }
  end

  def test_request_refuses_endpoints_that_would_sign_another_path
    c = client(FakeAdapter.new)
    ["a?b=1", "a#f", "a\\b", "a b", "a\nb", "./x", "a/../b", "a/%2e%2E/b", "a/%2e", "é", "a|b", "a%zz"].each do |endpoint|
      assert_raises(ArgumentError, endpoint.inspect) { c.request(:get, endpoint) }
    end
    assert_raises(ArgumentError) { c.request("", "a") }
    assert_raises(ArgumentError) { c.request(:get, "a", body: "raw") }
  end

  def test_a_body_less_post_sends_no_body_and_no_content_type
    adapter = FakeAdapter.new(response(200, ""))
    client(adapter).verifications.submit("v1")
    request = adapter.requests.first
    assert_nil request.body
    refute request.headers.key?("Content-Type")
    assert_equal "POST", request.verb
  end

  def test_an_empty_hash_sends_no_body_and_a_delete_with_a_body_sends_it
    adapter = FakeAdapter.new(response(200, verification_json))
    client(adapter).verifications.erase_personal_data("v1", reason_code: "other", reason: "é")
    request = adapter.requests.first
    assert_equal "DELETE", request.verb
    assert_bytes_equal '{"reason_code":"other","reason":"é"}', request.body
    assert_equal "application/json", request.headers["Content-Type"]
    assert_equal Encoding::BINARY, request.body.encoding
  end
end
