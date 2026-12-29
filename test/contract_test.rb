# frozen_string_literal: true

require "test_helper"

# Keeps the SDK honest against the bundled openapi.json (refreshed with `rake sync_spec`) and
# against AGENTS.md. It is the Ruby port of the Python SDK's tests/test_api_contract.py and the
# Go SDK's contract_test.go.
class ContractTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  Operation = Struct.new(:verb, :path, :resource, :method, :response, :status, :returns_nil, :request_kind, :keywords_extra)

  RES = ProofAge::Resources

  OPERATIONS = {
    "workspace.get" => Operation.new(verb: "GET", path: "/workspace", resource: RES::Workspace, method: :get, response: ProofAge::WorkspaceInfo),
    "workspace.consent" => Operation.new(verb: "GET", path: "/consent", resource: RES::Workspace, method: :consent, response: ProofAge::ConsentInfo),
    "verifications.create" => Operation.new(verb: "POST", path: "/verifications", resource: RES::Verifications, method: :create,
      response: ProofAge::CreatedVerification, status: "201", request_kind: :json),
    "verifications.list" => Operation.new(verb: "GET", path: "/verifications", resource: RES::Verifications, method: :list,
      response: ProofAge::VerificationList),
    "verifications.each" => Operation.new(verb: "GET", path: "/verifications", resource: RES::Verifications, method: :each,
      response: ProofAge::VerificationList),
    "verifications.get" => Operation.new(verb: "GET", path: "/verifications/{verification}", resource: RES::Verifications, method: :get,
      response: ProofAge::Verification),
    "verifications.accept_consent" => Operation.new(verb: "POST", path: "/verifications/{verification}/consent", resource: RES::Verifications,
      method: :accept_consent, response: ProofAge::AcceptConsentResult, request_kind: :json),
    "verifications.upload_media" => Operation.new(verb: "POST", path: "/verifications/{verification}/media", resource: RES::Verifications,
      method: :upload_media, returns_nil: true, request_kind: :multipart, keywords_extra: %i[filename content_type]),
    "verifications.submit" => Operation.new(verb: "POST", path: "/verifications/{verification}/submit", resource: RES::Verifications,
      method: :submit, returns_nil: true),
    "verifications.document" => Operation.new(verb: "GET", path: "/verifications/{verification}/document", resource: RES::Verifications,
      method: :document, response: ProofAge::VerificationDocument),
    "verifications.download_media" => Operation.new(verb: "GET", path: "/verifications/{verification}/media/{media}", resource: RES::Verifications,
      method: :download_media),
    "verifications.download_media_to" => Operation.new(verb: "GET", path: "/verifications/{verification}/media/{media}", resource: RES::Verifications,
      method: :download_media_to),
    "verifications.estimation" => Operation.new(verb: "GET", path: "/verifications/{verification}/estimation", resource: RES::Verifications,
      method: :estimation, response: ProofAge::AgeEstimation),
    "verifications.block_face" => Operation.new(verb: "POST", path: "/verifications/{verification}/blocked-face", resource: RES::Verifications,
      method: :block_face, returns_nil: true, request_kind: :json),
    "verifications.erase_personal_data" => Operation.new(verb: "DELETE", path: "/verifications/{verification}/personal-data",
      resource: RES::Verifications, method: :erase_personal_data, response: ProofAge::Verification, request_kind: :json),
    "verifications.set_test_outcome" => Operation.new(verb: "POST", path: "/verifications/{verification}/test-outcome", resource: RES::Verifications,
      method: :set_test_outcome, response: ProofAge::Verification, request_kind: :json),
    "webhook_subscriptions.create" => Operation.new(verb: "POST", path: "/webhook-subscriptions", resource: RES::WebhookSubscriptions, method: :create,
      response: ProofAge::WebhookSubscription, status: "201", request_kind: :json),
    "webhook_subscriptions.list" => Operation.new(verb: "GET", path: "/webhook-subscriptions", resource: RES::WebhookSubscriptions, method: :list,
      response: ProofAge::WebhookSubscriptionList),
    "webhook_subscriptions.delete" => Operation.new(verb: "DELETE", path: "/webhook-subscriptions/{subscription}", resource: RES::WebhookSubscriptions,
      method: :delete, returns_nil: true)
  }.freeze

  def spec
    @spec ||= JSON.parse(File.read(File.join(ROOT, "openapi.json")))
  end

  def resolve(node)
    return node unless node.is_a?(Hash) && node["$ref"]
    spec.dig("components", "schemas", node["$ref"].split("/").last)
  end

  # Top-level property names, resolving $ref and merging allOf/anyOf/oneOf.
  def schema_properties(node)
    names = []
    walk = lambda do |n|
      m = resolve(n)
      next unless m.is_a?(Hash)
      %w[allOf anyOf oneOf].each { |key| (m[key] || []).each { |sub| walk.call(sub) } }
      names.concat((m["properties"] || {}).keys)
    end
    walk.call(node)
    names.uniq.sort
  end

  def operation_spec(op)
    spec.dig("paths", op.path, op.verb.downcase)
  end

  def keywords(op)
    op.resource.instance_method(op.method).parameters.filter_map { |kind, name| name if %i[key keyreq].include?(kind) }
  end

  def enum_values(node)
    m = resolve(node) || {}
    out = (m["enum"] || []).dup
    %w[allOf anyOf oneOf].each { |key| (m[key] || []).each { |sub| out.concat(enum_values(sub)) } }
    out.concat(enum_values(m["items"])) if m["items"]
    out.sort
  end

  def test_every_operation_exists_in_the_spec_and_every_spec_operation_is_covered
    mapped = OPERATIONS.values.map { |op| "#{op.verb} #{op.path}" }.uniq
    OPERATIONS.each { |name, op| refute_nil operation_spec(op), "#{name}: #{op.verb} #{op.path} is not in the spec" }
    count = 0
    spec["paths"].each do |path, methods|
      methods.each_key do |verb|
        next if verb == "parameters"
        count += 1
        assert_includes mapped, "#{verb.upcase} #{path}", "no SDK method covers #{verb.upcase} #{path}"
      end
    end
    assert_equal 17, count, "the spec has #{count} operations, the SDK was written for 17: review the new ones"
  end

  def test_the_resources_have_no_public_method_outside_the_table
    known = OPERATIONS.values.group_by(&:resource).transform_values { |ops| ops.map(&:method) }
    known.each do |resource, methods|
      own = resource.public_instance_methods(false)
      assert_empty own - methods, "#{resource} has methods the contract table does not know"
      assert_empty methods - own, "#{resource} lacks methods the table lists"
    end
  end

  def test_request_keywords_match_the_spec
    OPERATIONS.each do |name, op|
      case op.request_kind
      when :json, :multipart
        content = operation_spec(op).dig("requestBody", "content")
        schema = content.dig("application/json", "schema") || content.dig("multipart/form-data", "schema")
        want = schema_properties(schema)
        got = (keywords(op) - [:idempotency_key] - (op.keywords_extra || [])).map(&:to_s).sort
        assert_equal want, got, "#{name}: keywords vs the spec's request properties"
      when nil
        next if %w[verifications.list verifications.each].include?(name)
        assert_empty keywords(op) - [:idempotency_key], "#{name} takes no request fields"
      end
    end
  end

  def test_query_keywords_match_the_spec
    OPERATIONS.each do |name, op|
      want = (operation_spec(op)["parameters"] || []).select { |p| p["in"] == "query" }.map { |p| p["name"] }.sort
      got = %w[verifications.list verifications.each].include?(name) ? keywords(op).map(&:to_s).sort : []
      assert_equal want, got, "#{name}: query parameters"
    end
  end

  def response_properties(op)
    operation_spec(op)["responses"].each do |code, response|
      next unless code.start_with?("2")
      next if op.status && code != op.status
      schema = response.dig("content", "application/json", "schema")
      return schema_properties(schema) if schema
    end
    []
  end

  def test_response_classes_match_the_spec_where_it_describes_them
    checked = []
    OPERATIONS.each do |name, op|
      props = response_properties(op)
      next if props.empty? || op.response.nil?
      declared = op.response.fields.keys.map(&:to_s).sort
      # Create and erase do not return the expected details; Verification declares them for get.
      declared -= ["expected_details"] if %w[verifications.create verifications.erase_personal_data].include?(name)
      assert_equal props, declared, "#{name}: response fields"
      checked << name
    end
    assert_equal %w[
      verifications.accept_consent verifications.create verifications.document verifications.each verifications.erase_personal_data
      verifications.estimation verifications.get verifications.list verifications.set_test_outcome
      webhook_subscriptions.create webhook_subscriptions.list workspace.consent workspace.get
    ], checked.sort, "the spec started or stopped describing a response: review the SDK"
  end

  def test_every_response_class_reads_every_declared_field_from_an_empty_object
    OPERATIONS.each_value do |op|
      next unless op.response
      object = op.response.new({})
      op.response.fields.each_key { |field| assert_nil object.public_send(field), "#{op.response}##{field}" }
    end
  end

  def test_webhook_event_matches_the_webhook_schema
    schema = spec.dig("webhooks", "verificationDecision", "post", "requestBody", "content", "application/json", "schema")
    assert_equal schema_properties(schema), ProofAge::WebhookEvent.fields.keys.map(&:to_s).sort
    reauth = schema_properties(resolve(schema)["properties"]["reauth"])
    assert_equal reauth, ProofAge::Reauth.fields.keys.map(&:to_s).sort
  end

  def test_methods_returning_nil_are_exactly_the_ones_the_spec_declares_without_a_body
    # The calls whose 2xx the spec declares without JSON content.
    %w[verifications.upload_media verifications.submit verifications.block_face].each do |name|
      op = OPERATIONS[name]
      operation_spec(op)["responses"].each do |code, response|
        next unless code.start_with?("2")
        refute response.dig("content", "application/json"), "#{name} #{code} declares JSON"
      end
    end
    # The subscription delete answers 204; the spec declares it with application/json but no
    # properties.
    assert_empty response_properties(OPERATIONS["webhook_subscriptions.delete"])

    returns_nil = OPERATIONS.select { |_, op| op.returns_nil }.keys.sort
    assert_equal %w[verifications.block_face verifications.submit verifications.upload_media webhook_subscriptions.delete], returns_nil

    clock = FakeClock.new
    client = build_client(FakeAdapter.new { response(200, "") }, clock: clock)
    id = "0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b"
    assert_nil client.verifications.upload_media(id, file: "x", type: "selfie")
    assert_nil client.verifications.submit(id)
    assert_nil client.verifications.block_face(id)
    assert_nil client.webhook_subscriptions.delete("whs_1")
  end

  def test_agents_md_has_a_section_for_every_endpoint
    agents = File.read(File.join(ROOT, "AGENTS.md"))
    OPERATIONS.each do |name, op|
      next if name.end_with?("_to")
      assert_includes agents, "### #{op.verb} #{op.path} ", "AGENTS.md has no section for #{op.verb} #{op.path}"
    end
  end

  def test_agents_md_names_every_method_and_error_class
    agents = File.read(File.join(ROOT, "AGENTS.md"))
    OPERATIONS.each do |name, op|
      resource, method = name.split(".")
      assert_includes agents, "client.#{resource}.#{method}", "AGENTS.md does not name client.#{resource}.#{method}"
    end
    %w[AuthenticationError PaymentRequiredError PermissionDeniedError NotFoundError ConflictError ValidationError RateLimitError ServerError
      UnexpectedResponseError TransportError TimeoutError ConfigurationError WebhookVerificationError].each do |klass|
      assert_includes agents, klass
    end
  end

  def test_enums_match_the_spec
    block = spec.dig("paths", "/verifications/{verification}/blocked-face", "post", "requestBody", "content", "application/json", "schema")
    assert_equal ProofAge::BlockFaceReasonCode::ALL.sort, enum_values(resolve(block)["properties"]["reason_code"])
    erase = spec.dig("paths", "/verifications/{verification}/personal-data", "delete", "requestBody", "content", "application/json", "schema")
    assert_equal ProofAge::ErasureReasonCode::ALL.sort, enum_values(resolve(erase)["properties"]["reason_code"])
    outcome = spec.dig("paths", "/verifications/{verification}/test-outcome", "post", "requestBody", "content", "application/json", "schema")
    assert_equal ProofAge::TestOutcome::ALL.sort, enum_values(resolve(outcome)["properties"]["status"])
    test_document = resolve(outcome)["properties"]["document"]
    assert_equal ProofAge::DocumentType::ALL.sort, test_document.dig("properties", "type", "enum").compact.sort
    assert_equal ProofAge::DocumentGender::ALL.sort, test_document.dig("properties", "gender", "enum").compact.sort
    names = ProofAge::DocumentInfo.fields.keys - [:fields] + ProofAge::DocumentFields.fields.keys
    assert_equal names.map(&:to_s).sort, schema_properties(test_document)
    upload = resolve(spec.dig("paths", "/verifications/{verification}/media", "post", "requestBody", "content", "multipart/form-data", "schema"))
    assert_equal ProofAge::MediaType::ALL.sort, enum_values(upload["properties"]["type"])
    assert_equal ProofAge::DocumentSide::ALL.sort, enum_values(upload["properties"]["side"])
    assert_equal (ProofAge::DocumentType::ALL - ["other"]).sort, enum_values(upload["properties"]["document"])
  end

  def test_subscription_and_list_statuses_are_known_statuses
    schema = spec.dig("paths", "/webhook-subscriptions", "post", "requestBody", "content", "application/json", "schema")
    assert_equal ProofAge::VerificationStatus::SUBSCRIBABLE.sort, enum_values(resolve(schema)["properties"]["statuses"])
    description = spec.dig("paths", "/verifications", "get", "parameters").find { |p| p["name"] == "status" }["description"].to_s
    ProofAge::VerificationStatus::FILTERABLE.each do |status|
      assert_includes description, "`#{status}`", "the status filter's description does not name #{status}"
    end
  end

  def test_idempotency_key_is_a_header_of_exactly_the_two_creates
    keyed = []
    spec["paths"].each do |path, methods|
      methods.each do |verb, op|
        next if verb == "parameters"
        keyed << "#{verb.upcase} #{path}" if (op["parameters"] || []).any? { |p| p["in"] == "header" && p["name"] == "Idempotency-Key" }
      end
    end
    assert_equal ["POST /verifications", "POST /webhook-subscriptions"], keyed.sort
    OPERATIONS.each do |name, op|
      assert_equal keyed.include?("#{op.verb} #{op.path}"), keywords(op).include?(:idempotency_key), "#{name}: idempotency_key keyword vs the spec's header"
    end
  end

  def test_create_refusals_are_documented_by_the_spec
    responses = spec.dig("paths", "/verifications", "post", "responses")
    assert_includes JSON.generate(responses["401"]), "MISSING_SIGNATURE"
    assert_includes JSON.generate(responses["404"]), "REFERENCE_VERIFICATION_NOT_FOUND"
    assert_includes JSON.generate(responses["429"]), "REAUTH_RATE_LIMITED"
    %w[REFERENCE_NOT_APPROVED REFERENCE_NOT_SUPPORTED REFERENCE_UNAVAILABLE].each do |code|
      assert_includes JSON.generate(responses["422"]), code
    end
  end
end
