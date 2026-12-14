# frozen_string_literal: true

require "test_helper"
require "base64"
require "digest"
require "json"

# Runs the conformance fixtures of the ProofAge SDK standard (vendored under test/sdk-standard/
# by scripts/sync.rb). One test per case; a case of a kind the runner does not know fails.
class StandardTest < Minitest::Test
  STANDARD = File.expand_path("sdk-standard", __dir__)
  MANIFEST = JSON.parse(File.binread(File.join(STANDARD, "manifest.json")))
  FIXTURE_FILES = MANIFEST["files"].select { |_, entry| entry.key?("kinds") }.keys.freeze

  def self.fixture(name)
    JSON.parse(File.binread(File.join(STANDARD, "fixtures", "#{name}.json")).force_encoding(Encoding::UTF_8))
  end

  # Every case of every fixture file, as [file_name, file_data, case].
  def self.all_cases
    FIXTURE_FILES.flat_map do |path|
      name = File.basename(path, ".json")
      data = fixture(name)
      cases = (name == "hmac-vectors") ? data.values_at("json", "multipart", "timestamped", "webhook").flatten(1) : data.fetch("cases")
      cases.map { |kase| [name, data, kase] }
    end
  end

  # The dispatch table: kind => the instance method that runs a case of that kind.
  RUNNERS = {
    "hmac.request" => :run_hmac_request,
    "hmac.multipart" => :run_hmac_multipart,
    "hmac.timestamped" => :run_hmac_timestamped,
    "hmac.webhook" => :run_hmac_webhook,
    "error.response" => :run_error_response,
    "error.transport" => :run_error_transport,
    "webhook.verify" => :run_webhook_verify,
    "webhook.sign" => :run_webhook_sign
  }
  # Kinds whose runner a later task writes (removed in the last task).
  PENDING = %w[
    retry.sequence pagination.iterate path.segment
  ].freeze

  def run_case(file, kase)
    kind = kase["kind"]
    if RUNNERS.key?(kind)
      send(RUNNERS.fetch(kind), file, kase)
    elsif PENDING.include?(kind)
      skip "runner pending: #{kind}"
    else
      flunk "unknown fixture kind #{kind.inspect} (case #{kase["name"].inspect})"
    end
  end

  seen = {}
  all_cases.each do |file_name, file, kase|
    base = "test_case_#{file_name.tr("-", "_")}_#{kase["name"].gsub(/\W+/, "_")}"
    base = "#{base}_#{seen[base] += 1}" if seen.key?(base)
    seen[base] ||= 1
    define_method(base) { run_case(file, kase) }
  end

  # --- integrity -------------------------------------------------------------------------

  def test_vendored_files_match_the_manifest
    MANIFEST["files"].each do |path, entry|
      assert_equal entry["sha256"], Digest::SHA256.hexdigest(File.binread(File.join(STANDARD, path))), path
    end
    on_disk = %w[fixtures schemas shared].flat_map { |dir| Dir.children(File.join(STANDARD, dir)).map { |f| "#{dir}/#{f}" } }
    assert_equal MANIFEST["files"].keys.sort, on_disk.sort, "vendored files and the manifest list the same paths"
  end

  def test_the_manifest_is_valid
    assert_equal %w[files standard], MANIFEST.keys.sort
    assert_match(/\A[0-9]+\z/, MANIFEST["standard"])
    MANIFEST["files"].each do |path, entry|
      assert_match(%r{\A(fixtures|schemas|shared)/[A-Za-z0-9._-]+\z}, path)
      assert_match(/\A[0-9a-f]{64}\z/, entry["sha256"], path)
      assert_empty entry.keys - %w[sha256 kinds], path
    end
  end

  def test_the_vendored_standard_is_version_1
    assert_equal "1", MANIFEST["standard"]
  end

  def test_every_fixture_file_is_the_schema_version_this_runner_reads
    FIXTURE_FILES.each do |path|
      assert_equal 1, self.class.fixture(File.basename(path, ".json"))["version"], "#{path} changed version: review the fixture changes"
    end
  end

  def test_every_case_kind_is_listed_in_the_manifest
    listed = MANIFEST["files"].values.flat_map { |entry| entry["kinds"] || [] }
    self.class.all_cases.each { |_, _, kase| assert_includes listed, kase["kind"], kase["name"] }
  end

  def test_every_kind_has_a_runner_or_is_pending
    kinds = MANIFEST["files"].values.flat_map { |entry| entry["kinds"] || [] }.uniq.sort
    assert_equal kinds, (RUNNERS.keys | PENDING).sort
    assert_empty RUNNERS.keys & PENDING
  end

  def test_an_unknown_kind_fails
    error = assert_raises(Minitest::Assertion) { run_case({}, {"kind" => "x.unknown-kind", "name" => "unknown kind"}) }
    refute_kind_of Minitest::Skip, error
    assert_includes error.message, "unknown fixture kind \"x.unknown-kind\""
  end

  def test_gitattributes_pin_the_bytes
    attributes = File.read(File.expand_path("../.gitattributes", __dir__)).lines.map(&:strip)
    ["test/sdk-standard/** -text", "AGENTS.md text eol=lf", "lib/proofage/facts.rb text eol=lf"].each do |line|
      assert_includes attributes, line
    end
  end

  # --- hmac.* ----------------------------------------------------------------------------

  def normalized_query(raw)
    return "" if raw.nil?
    ProofAge::Signing.query_string(URI.decode_www_form(raw).to_h)
  end

  def file_hashes(files)
    files.map do |file|
      digest = ProofAge::Signing.sha256_hex(file["content_base64"].unpack1("m"))
      assert_equal file["sha256"], digest, "sha256 of #{file["filename"]}"
      digest
    end
  end

  def assert_signed(file, kase, canonical)
    assert_bytes_equal kase["canonical"], canonical, kase["name"]
    assert_equal kase["expected"], ProofAge::Signing.hmac_hex(file["secret"], canonical), kase["name"]
  end

  def run_hmac_request(file, kase)
    canonical = ProofAge::Signing.canonical_json(kase["method"], kase["path"], normalized_query(kase["query"]), kase["body"], "")
    assert_signed(file, kase, canonical)
  end

  def run_hmac_multipart(file, kase)
    canonical = ProofAge::Signing.canonical_multipart(kase["method"], kase["path"], "", kase["fields"], file_hashes(kase["files"]), "")
    assert_signed(file, kase, canonical)
  end

  def run_hmac_timestamped(file, kase)
    timestamp = kase["timestamp"].to_s
    canonical = case kase["form"]
    when "json"
      ProofAge::Signing.canonical_json(kase["method"], kase["path"], normalized_query(kase["query"]), kase["body"], timestamp)
    when "multipart"
      ProofAge::Signing.canonical_multipart(kase["method"], kase["path"], "", kase["fields"], file_hashes(kase["files"]), timestamp)
    else
      flunk "unknown form #{kase["form"].inspect}"
    end
    assert canonical.b.start_with?("#{timestamp}.".b), "the canonical string starts with the timestamp"
    assert_signed(file, kase, canonical)
  end

  def run_hmac_webhook(file, kase)
    secret = file["secret"]
    timestamp = kase["timestamp"]
    assert_equal kase["expected"], ProofAge::Webhook.sign(kase["payload"], secret_key: secret, timestamp: timestamp), kase["name"]
    verify = ->(signature) do
      ProofAge::Webhook.verify_signature!(
        raw_body: kase["payload"], signature: signature, timestamp: timestamp.to_s, auth_client: "pk",
        api_key: "pk", secret_key: secret, now: timestamp
      )
    end
    assert verify.call(kase["expected"]), "#{kase["name"]}: raw-body signature refused"
    return unless kase["expected_canonical"]

    assert verify.call(kase["expected_canonical"]), "#{kase["name"]}: canonical signature refused"
    canonical = ProofAge::CanonicalJSON.canonicalize(kase["payload"])
    refute_nil canonical
    refute_equal kase["payload"].b, canonical
    assert_equal kase["expected_canonical"], ProofAge::Webhook.sign(canonical, secret_key: secret, timestamp: timestamp)
  end

  # --- error.* ---------------------------------------------------------------------------

  ERROR_KINDS = {
    "bad_request" => ProofAge::BadRequestError, "authentication" => ProofAge::AuthenticationError,
    "payment_required" => ProofAge::PaymentRequiredError, "permission" => ProofAge::PermissionDeniedError,
    "not_found" => ProofAge::NotFoundError, "conflict" => ProofAge::ConflictError,
    "validation" => ProofAge::ValidationError, "rate_limit" => ProofAge::RateLimitError,
    "server" => ProofAge::ServerError, "network" => ProofAge::TransportError,
    "webhook_verification" => ProofAge::WebhookVerificationError, "base" => ProofAge::APIError
  }.freeze

  # +expect+ is an error expectation: error_kind, status, code, and optionally retry_after and
  # field_errors, which are compared only when the key is present.
  def assert_error_kind(error, expect)
    kind = expect.fetch("error_kind")
    assert_kind_of ERROR_KINDS.fetch(kind), error, "error kind #{kind}"
    assert_kind_of ProofAge::Error, error
    assert_instance_of ProofAge::APIError, error if kind == "base"
    if kind == "webhook_verification"
      assert_same_or_nil expect["code"], error.code
      return
    end
    return if kind == "network"

    assert_equal expect["status"], error.status
    assert_same_or_nil expect["code"], error.code
    if expect.key?("retry_after")
      if expect["retry_after"].nil?
        assert_nil error.retry_after
      else
        assert_in_delta expect["retry_after"], error.retry_after, 0.001
      end
    end
    assert_same_or_nil expect["field_errors"], error.validation_errors if expect.key?("field_errors")
  end

  def assert_same_or_nil(expected, actual)
    expected.nil? ? assert_nil(actual) : assert_equal(expected, actual)
  end

  def run_error_response(file, kase)
    response = kase["response"]
    adapter = FakeAdapter.new(ProofAge::HTTP::Response.new(status: response["status"], headers: response["headers"], body: response["body"].b))
    client = build_client(adapter, retry_attempts: 1)
    error = assert_raises(ProofAge::Error) { client.verifications.get(file["args"]["verification"]) }
    assert_error_kind(error, kase["expect"])
    assert_equal 1, adapter.requests.size
  end

  def run_error_transport(file, kase)
    raised = (kase["transport"] == "not_sent") ? ProofAge::HTTP::ConnectError.new("connection refused") : ProofAge::HTTP::TimeoutError.new("timed out")
    adapter = FakeAdapter.new(raised)
    client = build_client(adapter, retry_attempts: 1)
    error = assert_raises(ProofAge::Error) { client.verifications.get(file["args"]["verification"]) }
    assert_error_kind(error, kase["expect"])
    assert_same raised, error.cause
  end

  # --- webhook.* -------------------------------------------------------------------------

  def run_webhook_verify(file, kase)
    options = {api_key: file["api_key"], secret_key: file["secret"], tolerance: kase.fetch("tolerance", file["tolerance"]), now: kase["now"]}
    expect = kase["expect"]
    unless expect["valid"]
      error = assert_raises(ProofAge::Error) { ProofAge::Webhook.verify!(kase["body"].b, kase["headers"], **options) }
      assert_error_kind(error.tap { |e| assert_kind_of ProofAge::WebhookVerificationError, e }, {"error_kind" => "webhook_verification", "code" => expect["code"]})
      return
    end

    event = ProofAge::Webhook.verify!(kase["body"].b, kase["headers"], **options)
    wanted = expect["event"]
    assert_equal wanted["verification_id"], event.verification_id
    assert_equal wanted["event"], event.event
    assert_equal wanted["status"], event.status
    assert_same_or_nil wanted["reason"], event.reason
    assert_same_or_nil wanted["delivery_id"], event.delivery_id
    Array(expect["unknown"]).each do |field|
      case field
      when "status"
        refute event.final?
        refute event.approved?
        refute event.needs_resubmission?
      when "reason"
        assert_nil event.reason_info
      when "event"
        refute_includes ProofAge::WebhookEventKind::ALL, event.event
      end
    end
  end

  def run_webhook_sign(file, kase)
    require "proofage/testing"
    hook = ProofAge::Testing.signed_webhook(
      kase["payload"], api_key: file["api_key"], secret_key: file["secret"], timestamp: kase["timestamp"], delivery_id: kase["delivery_id"]
    )
    assert_equal kase["payload"], JSON.parse(hook.body.dup.force_encoding(Encoding::UTF_8))
    assert_equal OpenSSL::HMAC.hexdigest("SHA256", file["secret"], "#{kase["timestamp"]}.".b + hook.body), hook.headers["X-HMAC-Signature"]
    assert_equal kase["timestamp"].to_s, hook.headers["X-Timestamp"]
    assert_equal file["api_key"], hook.headers["X-Auth-Client"]
    delivery = hook.headers["X-ProofAge-Webhook-Delivery-Id"]
    kase["delivery_id"] ? assert_equal(kase["delivery_id"], delivery) : refute_empty(delivery.to_s)
    event = ProofAge::Webhook.verify!(hook.body, hook.headers, api_key: file["api_key"], secret_key: file["secret"], tolerance: file["tolerance"], now: kase["timestamp"])
    assert_equal delivery, event.delivery_id
  end
end
