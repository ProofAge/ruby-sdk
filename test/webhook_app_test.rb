# frozen_string_literal: true

require "test_helper"
require "rack"
require "rack/lint"
require "rack/mock_request"

class WebhookAppTest < Minitest::Test
  PK = "pk_test_webhook"
  SK = "sk_test_webhook_secret"
  BODY = '{"verification_id":"0192a3b4","status":"approved","timestamp":"2026-12-06T10:00:00+00:00"}'

  def build(**options, &handler)
    @events = []
    handler ||= ->(event, env) { @events << [event, env] }
    ProofAge::WebhookApp.new(api_key: PK, secret_key: SK, **options, &handler)
  end

  def env_for(body = BODY, timestamp: Time.now.to_i, headers: {}, **mock)
    sig = ProofAge::Webhook.sign(body, secret_key: SK, timestamp: timestamp)
    env = Rack::MockRequest.env_for("/hook", method: "POST", input: body, **mock)
    env.merge!("HTTP_X_HMAC_SIGNATURE" => sig, "HTTP_X_TIMESTAMP" => timestamp.to_s, "HTTP_X_AUTH_CLIENT" => PK,
      "HTTP_X_PROOFAGE_WEBHOOK_DELIVERY_ID" => "d-1")
    env.merge!(headers)
  end

  def call(app, env)
    Rack::Lint.new(app).call(env)
  end

  def assert_empty_response(response, status)
    code, headers, body = response
    assert_equal status, code
    assert_equal "text/plain", headers["content-type"]
    assert_equal headers.keys.map(&:downcase), headers.keys, "header names are lower-case"
    chunks = []
    body.each { |chunk| chunks << chunk }
    assert_equal "", chunks.join
  end

  def test_a_valid_delivery_runs_the_block_and_answers_200_with_an_empty_body
    app = build
    assert_empty_response call(app, env_for), 200
    event, env = @events.first
    assert_equal "approved", event.status
    assert_equal "d-1", event.delivery_id
    assert_kind_of Hash, env
  end

  def test_failed_checks_answer_the_errors_status_and_never_run_the_block
    app = build
    assert_empty_response call(app, env_for(headers: {"HTTP_X_HMAC_SIGNATURE" => "0" * 64})), 401
    assert_empty_response call(app, env_for(headers: {"HTTP_X_AUTH_CLIENT" => "other"})), 401
    assert_empty_response call(app, env_for(timestamp: Time.now.to_i - 1000)), 401
    assert_empty_response call(app, env_for("")), 400
    assert_empty_response call(app, env_for("[1]")), 400
    assert_empty @events
  end

  def test_a_misconfigured_app_answers_500
    app = ProofAge::WebhookApp.new(api_key: PK, secret_key: nil) {}
    with_env("PROOFAGE_SECRET_KEY" => nil, "PROOFAGE_API_KEY" => nil) do
      assert_empty_response call(app, env_for), 500
    end
  end

  def test_an_oversized_body_is_413_by_content_length_and_by_reading
    app = build(max_body_bytes: 20)
    assert_empty_response call(app, env_for(BODY, headers: {"CONTENT_LENGTH" => "21"})), 413
    chunked = env_for(BODY)
    chunked.delete("CONTENT_LENGTH")
    assert_empty_response call(app, chunked), 413
    assert_empty @events
  end

  def test_the_cap_reads_at_most_max_plus_one_bytes
    reads = []
    input = Class.new do
      define_method(:initialize) { |reads| @reads = reads }
      define_method(:read) { |length = nil, *| (@reads << length) && ("x" * (length || 0)) }
    end.new(reads)
    env = env_for(BODY)
    env["rack.input"] = input
    env.delete("CONTENT_LENGTH")
    app = build(max_body_bytes: 100)
    assert_equal 413, app.call(env).first
    assert_equal [101], reads
  end

  def test_rack_3_1_may_give_a_nil_input_and_an_input_that_cannot_rewind
    app = build
    env = env_for("")
    env["rack.input"] = nil
    assert_equal 400, app.call(env).first, "an empty signed body is not an event"

    unrewindable = Class.new do
      define_method(:initialize) { |data| @io = StringIO.new(data) }
      define_method(:read) { |*args| @io.read(*args) }
    end
    env = env_for(BODY)
    env["rack.input"] = unrewindable.new(BODY)
    assert_equal 200, app.call(env).first
  end

  def test_the_input_is_rewound_after_reading_when_it_can_be
    env = env_for(BODY)
    build.call(env)
    assert_equal BODY, env["rack.input"].read
  end

  def test_an_exception_from_the_block_is_re_raised_by_default
    app = build { |_event, _env| raise "boom" }
    error = assert_raises(RuntimeError) { app.call(env_for) }
    assert_equal "boom", error.message
  end

  def test_rescue_errors_answers_500_and_writes_class_and_message_only
    app = build(rescue_errors: true) { |_event, _env| raise ArgumentError, "bad thing" }
    errors = StringIO.new
    env = env_for
    env["rack.errors"] = errors
    response = call(app, env)
    assert_empty_response response, 500
    assert_equal "proofage webhook handler failed: ArgumentError: bad thing\n", errors.string
    refute_includes errors.string, SK
  end

  def test_keys_fall_back_to_the_configuration_and_the_environment
    ProofAge.configure do |c|
      c.api_key = PK
      c.secret_key = SK
    end
    events = []
    app = ProofAge::WebhookApp.new { |event| events << event }
    assert_empty_response call(app, env_for), 200
    assert_equal 1, events.size
  end

  def test_the_method_is_not_checked
    app = build
    assert_empty_response call(app, env_for(method: "PUT")), 200
  end

  def test_inspect_shows_no_keys
    refute_includes build.inspect, SK
    refute_includes build.inspect, PK
  end

  def test_a_block_is_required
    assert_raises(ArgumentError) { ProofAge::WebhookApp.new }
  end

  def test_it_can_be_mounted_through_rack_builder
    sent = []
    app = Rack::Builder.new do
      map("/webhooks/proofage") { run ProofAge::WebhookApp.new(api_key: PK, secret_key: SK) { |e| sent << e.verification_id } }
    end
    env = env_for(BODY)
    env["PATH_INFO"] = "/webhooks/proofage"
    env["SCRIPT_NAME"] = ""
    assert_equal 200, Rack::Lint.new(app).call(env).first
    assert_equal ["0192a3b4"], sent
  end
end
