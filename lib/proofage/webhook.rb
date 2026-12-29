# frozen_string_literal: true

require "openssl"

module ProofAge
  # The JSON body of a ProofAge webhook. Its timestamps stay Strings and its loosely specified
  # blocks are returned as received (a Hash, or an Array when the sender passes a PHP empty
  # array through, or nil), so a format change on the sender's side never makes parsing fail:
  # ProofAge retries a delivery the receiver refused.
  #
  # Dispatch on {#event} first: +status.updated+ (or no +event+, a retry of a delivery created
  # before the field existed) is every webhook you already know, the verification moved to
  # +status+. +data.updated+ means someone on the tenant's team corrected document fields the
  # reader got wrong: +status+ is the current one and a correction never changes it, +document+
  # holds the corrected values and +changed_fields+ names what changed. It is not a decision.
  class WebhookEvent < Model
    include StatusReading

    field :verification_id
    # "status.updated" or "data.updated". A body without +event+ (or with a null one: a retry of
    # a delivery created before the field existed) is +status.updated+, so this is never nil.
    # An event added later arrives as a plain String. +event["event"]+ and {#to_h} still show
    # what was received.
    field :event
    remove_method :event

    # @return [String]
    def event
      received = self["event"]
      received.nil? ? WebhookEventKind::STATUS_UPDATED : received
    end
    # A {VerificationStatus} value; on data.updated the current status, unchanged.
    field :status
    field :external_id
    field :external_metadata
    # A reason code, only on resubmission_requested, declined and a review caused by expected
    # details; otherwise nil.
    field :reason
    field :timestamp
    # As {Resources::Verifications#document} returns it, without media; nil on a body sent
    # before it existed, on a subscription delivery without include_document_data, and when
    # the workspace's webhook_include_document_data is false.
    field :document
    # Only on a face re-verification; its document fields are all null.
    field :reauth
    # Only on a verification created with expected details. A delivery without document data
    # keeps each +result+ and has no +expected+ or +document+.
    field :expected_details, ExpectedDetails
    # Only on data.updated: the names of what the correction changed (document.fields keys, or
    # type, issuing_country, issuing_subdivision), no values.
    field :changed_fields
    # The three duplicate_* keys appear together, only when a duplicate face was found.
    field :duplicate_detected
    field :duplicate_count
    # { "verification_id", "external_id" } of the first duplicate.
    field :duplicate_of
    # Technical signals (ip_address, ip_country_code, ...), when any were collected and the
    # workspace or subscription includes document data.
    field :fingerprint_signals
    # After a console approve/decline: action, reason, source, performed_by (nil without
    # document data), source_status, source_reason.
    field :manual_moderation

    # The X-ProofAge-Webhook-Delivery-Id header, not part of the body. It stays the same on
    # every automatic retry of one delivery (a manual resend gets a new one): de-duplicate
    # ProofAge's retries on it. It is not covered by the signature, so it is no defence against
    # a replay; also apply status changes idempotently.
    # @return [String, nil]
    attr_reader :delivery_id
    # The body as received (binary).
    # @return [String, nil]
    attr_reader :raw_body
    # The verified X-HMAC-Signature. ProofAge signs every automatic retry again with a new
    # timestamp, so it is not a key for ProofAge's retries (the delivery ID is); it is the key
    # for refusing a replay inside the timestamp window.
    # @return [String, nil]
    attr_reader :signature

    def initialize(data = {}, raw_body: nil, delivery_id: nil, signature: nil)
      super(data)
      @raw_body = raw_body
      @delivery_id = delivery_id
      @signature = signature
    end

    # Whether the verification moved to {#status} (an absent +event+ counts).
    def status_updated?
      event == WebhookEventKind::STATUS_UPDATED
    end

    # Whether someone corrected document fields (not a decision).
    def data_updated?
      event == WebhookEventKind::DATA_UPDATED
    end
  end

  # Verification of incoming webhooks. See {.verify_signature!} for the core check,
  # {.verify!} and {.verify_request!} for the helpers that also parse the event, and
  # {WebhookApp} for a ready Rack endpoint.
  module Webhook
    CODE_MISSING_SIGNATURE = "MISSING_SIGNATURE"
    CODE_MISSING_TIMESTAMP = "MISSING_TIMESTAMP"
    CODE_MISSING_AUTH_CLIENT = "MISSING_AUTH_CLIENT"
    CODE_CONFIGURATION_ERROR = "CONFIGURATION_ERROR"
    CODE_INVALID_AUTH_CLIENT = "INVALID_AUTH_CLIENT"
    CODE_TIMESTAMP_TOO_OLD = "TIMESTAMP_TOO_OLD"
    CODE_INVALID_SIGNATURE = "INVALID_SIGNATURE"
    # The signature is valid but the body is empty, not a JSON object, or does not parse (400).
    CODE_INVALID_PAYLOAD = "INVALID_PAYLOAD"
    # The body is larger than +max_body_bytes+ (413).
    CODE_PAYLOAD_TOO_LARGE = "PAYLOAD_TOO_LARGE"

    HEADER_SIGNATURE = "X-HMAC-Signature"
    HEADER_TIMESTAMP = "X-Timestamp"
    HEADER_AUTH_CLIENT = "X-Auth-Client"
    HEADER_DELIVERY_ID = "X-ProofAge-Webhook-Delivery-Id"

    DEFAULT_TOLERANCE = 300
    DEFAULT_MAX_BODY_BYTES = 1024 * 1024
    # A body larger than this is verified against its raw bytes only, never re-encoded.
    CANONICAL_FALLBACK_MAX_BYTES = 128 * 1024

    module_function

    # Checks the signature of a delivery whose raw body you already hold. The checks run in
    # a fixed order and each raises {WebhookVerificationError}:
    #
    # 1. a repeated header (an Array, or a String containing a comma) is INVALID_SIGNATURE;
    # 2. MISSING_SIGNATURE, 3. MISSING_TIMESTAMP, 4. MISSING_AUTH_CLIENT;
    # 5. keys not configured: CONFIGURATION_ERROR (500);
    # 6. the auth client is not the API key: INVALID_AUTH_CLIENT;
    # 7. a timestamp that is not 1 to 12 digits: MISSING_TIMESTAMP;
    # 8. a timestamp further than +tolerance+ from the clock: TIMESTAMP_TOO_OLD;
    # 9. the signature over "{timestamp}.{body}", first for the raw body and then for its
    #    canonical JSON re-encoding (a body a proxy or framework re-encoded still verifies):
    #    INVALID_SIGNATURE.
    #
    # All answer 401 except CONFIGURATION_ERROR. Pass the body **exactly as received**.
    #
    # @param raw_body [String] the bytes received
    # @param signature [String] the X-HMAC-Signature header
    # @param timestamp [String] the X-Timestamp header
    # @param auth_client [String] the X-Auth-Client header
    # @param api_key [String, nil] default +ProofAge.configuration+, then +PROOFAGE_API_KEY+
    # @param secret_key [String, nil] default +ProofAge.configuration+, then +PROOFAGE_SECRET_KEY+
    # @param tolerance [Numeric, nil] seconds; see {resolve_tolerance}
    # @param now [Time, Numeric, #call, nil] the clock; default the current time
    # @return [true]
    # @raise [WebhookVerificationError, ArgumentError] ArgumentError for a bad explicit +tolerance+
    def verify_signature!(raw_body:, signature:, timestamp:, auth_client:, api_key: nil, secret_key: nil,
      tolerance: nil, now: nil)
      limit = resolve_tolerance(tolerance)
      key, signer = Credentials.resolve(api_key: api_key, secret_key: secret_key)
      check!(raw_body, signature, timestamp, auth_client, key, signer, limit, now)
    end

    # Same as {.verify_signature!} with the keys already resolved; used by the helpers.
    #
    # @api private
    def check!(raw_body, signature, timestamp, auth_client, api_key, signer, limit, now)
      headers = [signature, timestamp, auth_client]
      if headers.any? { |value| value.is_a?(Array) || (value.is_a?(String) && value.include?(",")) }
        raise failure(CODE_INVALID_SIGNATURE, "a signature header is repeated")
      end
      sig = header_bytes(signature)
      ts = header_bytes(timestamp)
      client = header_bytes(auth_client)
      raise failure(CODE_MISSING_SIGNATURE, "X-HMAC-Signature header is required") if sig.empty?
      raise failure(CODE_MISSING_TIMESTAMP, "X-Timestamp header is required") if ts.empty?
      raise failure(CODE_MISSING_AUTH_CLIENT, "X-Auth-Client header is required") if client.empty?
      if api_key.nil? || api_key.empty? || signer.nil?
        raise failure(CODE_CONFIGURATION_ERROR, "webhook verification needs both the API key and the secret key", 500)
      end
      unless secure_compare(client, api_key.b)
        raise failure(CODE_INVALID_AUTH_CLIENT, "X-Auth-Client header is invalid")
      end
      raise failure(CODE_MISSING_TIMESTAMP, "X-Timestamp header is invalid") unless ts.match?(/\A[0-9]{1,12}\z/n)
      if (current_seconds(now) - ts.to_i).abs > limit
        raise failure(CODE_TIMESTAMP_TOO_OLD, "timestamp is outside the allowed tolerance")
      end

      body = raw_body.to_s.b
      return true if signature_matches?(sig, signer, ts, body)
      # The fallback runs a pure-Ruby scanner on input that is not yet authenticated: skip it for a
      # large body (the raw-body check above still applies).
      canonical = (body.bytesize <= CANONICAL_FALLBACK_MAX_BYTES) ? CanonicalJSON.canonicalize(body) : nil
      return true if canonical && canonical != body && signature_matches?(sig, signer, ts, canonical)
      raise failure(CODE_INVALID_SIGNATURE, "HMAC signature is invalid")
    end

    # Verifies a delivery whose raw body and headers you hold, then parses the event.
    #
    # @param raw_body [String] the bytes received (Rails: +request.raw_post+)
    # @param headers [Hash, #[]] a Rack env Hash (+HTTP_X_HMAC_SIGNATURE+), a Hash of header
    #   names in any case, or any object answering +[]+ with header names
    #   (+ActionDispatch::Http::Headers+)
    # @param max_body_bytes [Integer] a larger body is PAYLOAD_TOO_LARGE (413) before any hashing
    # @return [WebhookEvent]
    # @raise [WebhookVerificationError]
    def verify!(raw_body, headers, api_key: nil, secret_key: nil, tolerance: nil, now: nil,
      max_body_bytes: DEFAULT_MAX_BODY_BYTES)
      limit = resolve_tolerance(tolerance)
      body = raw_body.to_s.b
      raise too_large if body.bytesize > max_body_bytes
      key, signer = Credentials.resolve(api_key: api_key, secret_key: secret_key)
      verify_with(body, headers, key, signer, limit, now)
    end

    # Verifies a request (a +Rack::Request+ or an +ActionDispatch::Request+) and parses the
    # event. The body is read from +rack.input+ (at most +max_body_bytes+ + 1 bytes, refused
    # before any hashing when larger); an +ActionDispatch::Request+ is read with +raw_post+,
    # which reads everything, so prefer {WebhookApp} where a hard cap matters.
    #
    # @return [WebhookEvent]
    # @raise [WebhookVerificationError]
    def verify_request!(request, api_key: nil, secret_key: nil, tolerance: nil, now: nil,
      max_body_bytes: DEFAULT_MAX_BODY_BYTES)
      limit = resolve_tolerance(tolerance)
      env = request.env
      body = if request.respond_to?(:raw_post)
        request.raw_post.to_s.b.tap { |data| raise too_large if data.bytesize > max_body_bytes }
      else
        read_rack_body(env, max_body_bytes)
      end
      key, signer = Credentials.resolve(api_key: api_key, secret_key: secret_key)
      verify_with(body, env, key, signer, limit, now)
    end

    # The Rack-env flavour used by {WebhookApp}: reads the capped body and verifies it.
    #
    # @api private
    def verify_env!(env, key, signer, limit, now, max_body_bytes)
      verify_with(read_rack_body(env, max_body_bytes), env, key, signer, limit, now)
    end

    # Parses a webhook body without checking its signature. Use it after {.verify_signature!} in
    # a framework that gives you the raw bytes.
    #
    # @return [WebhookEvent]
    # @raise [WebhookVerificationError] INVALID_PAYLOAD (400) for an empty body, a body that is
    #   not a JSON object, or one that does not parse
    def parse(raw_body, delivery_id: nil, signature: nil)
      body = raw_body.to_s.b
      text = body.strip
      raise invalid_payload("the webhook body is not a JSON object") if text.empty? || !text.start_with?("{")
      utf8 = text.dup.force_encoding(Encoding::UTF_8)
      raise invalid_payload("the webhook body is not valid UTF-8") unless utf8.valid_encoding?
      data = begin
        JSON.parse(utf8)
      rescue JSON::ParserError, EncodingError
        raise invalid_payload("the webhook body does not decode")
      end
      raise invalid_payload("the webhook body is not a JSON object") unless data.is_a?(Hash)
      WebhookEvent.new(data, raw_body: body, delivery_id: delivery_id, signature: signature)
    end

    # The signature ProofAge sends for a webhook body: the hex HMAC-SHA256 of
    # "{timestamp}.{body}". For tests and mock senders.
    #
    # @return [String]
    def sign(raw_body, secret_key:, timestamp:)
      Signing.hmac_hex(secret_key.to_s.b, "#{timestamp}.".b + raw_body.to_s.b)
    end

    # The tolerance in seconds. +nil+ means +PROOFAGE_WEBHOOK_TOLERANCE+ (a positive integer,
    # else ignored), then 300. An explicit value must be an Integer, a Float, or anything
    # answering +to_f+ that is not a String (an +ActiveSupport::Duration+ such as +10.minutes+
    # works), finite and above zero. There is no "no limit" value: nothing switches the time
    # check off.
    #
    # @return [Numeric]
    # @raise [ArgumentError] for +0+, a negative value, +NaN+, infinity, a String, a Complex
    def resolve_tolerance(value)
      if value.nil?
        env = ENV["PROOFAGE_WEBHOOK_TOLERANCE"].to_s.strip
        if env.match?(/\A[0-9]+\z/)
          number = env.to_i
          return number if number > 0
        end
        return DEFAULT_TOLERANCE
      end
      unless !value.is_a?(String) && !value.is_a?(Complex) && !value.is_a?(Time) && value.respond_to?(:to_f)
        raise ArgumentError, "tolerance: must be a number of seconds (got #{value.class})"
      end
      seconds = begin
        Float(value.to_f)
      rescue ArgumentError, TypeError, RangeError
        raise ArgumentError, "tolerance: must be a number of seconds (got #{value.class})"
      end
      unless seconds.finite? && seconds > 0
        raise ArgumentError, "tolerance: must be a finite number of seconds above zero (got #{value.inspect})"
      end
      value.is_a?(Integer) ? value : seconds
    end

    # Compares two Strings in constant time: +OpenSSL.secure_compare+ (which hashes both
    # sides, so no length branch) when the openssl gem has it, else {fixed_time_compare}.
    def secure_compare(left, right)
      if OpenSSL.respond_to?(:secure_compare)
        OpenSSL.secure_compare(left, right)
      else
        fixed_time_compare(left, right)
      end
    end

    # A pure-Ruby constant-time comparison: both sides are hashed to 32 bytes first (so
    # lengths never branch), then compared with an XOR loop that never exits early.
    def fixed_time_compare(left, right)
      a = OpenSSL::Digest::SHA256.digest(left.to_s.b).bytes
      b = OpenSSL::Digest::SHA256.digest(right.to_s.b).bytes
      diff = 0
      a.each_with_index { |byte, index| diff |= byte ^ b[index] }
      diff.zero?
    end

    # Which comparison {secure_compare} uses on this runtime ("openssl" or "ruby"), for the
    # runtime harness.
    # @api private
    def secure_compare_backend
      OpenSSL.respond_to?(:secure_compare) ? "openssl" : "ruby"
    end

    # The value of a header from a Rack env Hash, a Hash of names in any case, or an object
    # answering +[]+. A repeated header comes back as an Array.
    #
    # @api private
    def header_value(headers, name)
      env_key = "HTTP_#{name.upcase.tr("-", "_")}"
      value = if headers.respond_to?(:each_pair)
        matches = []
        headers.each_pair do |key, item|
          text = key.to_s
          matches << item if text.casecmp?(name) || text == env_key
        end
        (matches.size > 1) ? matches : matches.first
      else
        item = headers[name]
        item.nil? ? headers[env_key] : item
      end
      (value.is_a?(Array) && value.size == 1) ? value.first : value
    end

    # @api private
    def verify_with(body, headers, key, signer, limit, now)
      signature = header_value(headers, HEADER_SIGNATURE)
      check!(body, signature, header_value(headers, HEADER_TIMESTAMP), header_value(headers, HEADER_AUTH_CLIENT),
        key, signer, limit, now)
      delivery = header_value(headers, HEADER_DELIVERY_ID)
      delivery = delivery.first if delivery.is_a?(Array)
      parse(body, delivery_id: delivery&.to_s, signature: signature.to_s.b)
    end

    # Reads a Rack request body with a cap: CONTENT_LENGTH is checked first, then the input is
    # read with +read(max + 1)+. +rack.input+ may be nil (Rack 3.1, an empty body) and may not
    # be rewindable. An input that can rewind is rewound before reading (a middleware that parsed
    # the body leaves it at the end) and again after.
    #
    # @api private
    def read_rack_body(env, max)
      declared = env["CONTENT_LENGTH"].to_s
      raise too_large if declared.match?(/\A[0-9]+\z/) && declared.to_i > max
      input = env["rack.input"]
      return String.new(encoding: Encoding::BINARY) if input.nil?
      rewind(input)
      data = (input.read(max + 1) || "").b
      rewind(input)
      raise too_large if data.bytesize > max
      data
    end

    # @api private
    def rewind(input)
      input.rewind if input.respond_to?(:rewind)
    rescue IOError, SystemCallError
      nil
    end

    # @api private
    def failure(code, message, status = 401)
      WebhookVerificationError.new(code, message, http_status: status)
    end

    # @api private
    def too_large
      failure(CODE_PAYLOAD_TOO_LARGE, "the webhook body is too large", 413)
    end

    # @api private
    def invalid_payload(message)
      failure(CODE_INVALID_PAYLOAD, message, 400)
    end

    # A header value as bytes (so an invalid UTF-8 header can never raise inside a regex).
    # @api private
    def header_bytes(value)
      value.nil? ? String.new(encoding: Encoding::BINARY) : value.to_s.b
    end

    # @api private
    def current_seconds(now)
      value = now.respond_to?(:call) ? now.call : now
      value = Time.now if value.nil?
      value.respond_to?(:to_i) ? value.to_i : Integer(value)
    end

    # @api private
    def signature_matches?(signature, signer, timestamp_header, body)
      expected = signer.call("#{timestamp_header}.".b + body)
      secure_compare(signature, expected)
    end
  end
end
