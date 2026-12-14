# frozen_string_literal: true

module ProofAge
  # Base class of every error the SDK raises on purpose. `rescue ProofAge::Error` catches
  # configuration problems, transport failures, API error answers and webhook refusals.
  #
  # An `ArgumentError` (not a ConfigurationError) is raised for a bad argument to a method
  # call: an empty ID, a file that is neither an IO nor bytes, and so on.
  class Error < StandardError; end

  # A bad setting, found by Client.new or by a call's own checks before anything is sent.
  # The message names the setting or variable to change and never contains a key.
  class ConfigurationError < Error; end

  # No usable answer: a refused or timed-out connection, a dropped connection, a TLS failure.
  # `cause` is the adapter's error (and its `cause` the original exception).
  class TransportError < Error; end

  # A connect, read or write wait exceeded `timeout`.
  class TimeoutError < TransportError; end

  # The API answered with an error status, or with an answer the SDK cannot use.
  #
  # Branch on {#code} (such as +FACE_NOT_FOUND+ or +TEST_WORKSPACE_ONLY+) for the reason, or
  # rescue the subclass for the kind:
  #
  #   begin
  #     client.verifications.get(id)
  #   rescue ProofAge::NotFoundError
  #   rescue ProofAge::APIError => e
  #     e.code == "FACE_NOT_FOUND"
  #   end
  class APIError < Error
    # @return [Integer] the HTTP status
    attr_reader :status
    # @return [String, nil] the API's machine-readable code, when it sent one
    attr_reader :code
    # @return [String] the API's own message, or a short description built from the status and body
    attr_reader :api_message
    # @return [Hash, nil] the normalised error detail whatever shape the API used: the "error"
    #   object, or the body without its field errors
    attr_reader :error_data
    # @return [Hash{String => Array<String>}, nil] a 422's field errors
    attr_reader :validation_errors
    # @return [Float, nil] the Retry-After wait of a 429 or 409, in seconds, when sent
    attr_reader :retry_after
    # @return [String, nil] the HTTP method of the failed request, upper case
    attr_reader :http_method
    # @return [String, nil] the signed path of the failed request, such as "/v1/verifications"
    attr_reader :path
    # @return [String, nil] the raw body, for logging. It never contains the secret key.
    attr_reader :response_body

    # Builds the error class that matches +status+ from a non-2xx answer.
    #
    # @api private
    def self.from_response(http_method:, path:, status:, body:, retry_after: nil, message: nil, unexpected: false)
      parsed = ErrorBody.parse(body)
      api_message = message || parsed.message
      if api_message.nil? || api_message.empty?
        api_message = "HTTP #{status}"
        snippet = ErrorBody.snippet(body)
        api_message += ": #{snippet}" unless snippet.empty?
      end
      klass = unexpected ? UnexpectedResponseError : class_for(status)
      klass.new(
        http_method: http_method, path: path, status: status, code: parsed.code, api_message: api_message,
        error_data: parsed.data, validation_errors: parsed.field_errors, retry_after: retry_after,
        response_body: ErrorBody.utf8(body)
      )
    end

    # @api private
    def self.class_for(status)
      case status
      when 400 then BadRequestError
      when 401 then AuthenticationError
      when 402 then PaymentRequiredError
      when 403 then PermissionDeniedError
      when 404 then NotFoundError
      when 409 then ConflictError
      when 422 then ValidationError
      when 429 then RateLimitError
      when 500..599 then ServerError
      else APIError
      end
    end

    def initialize(status: nil, code: nil, api_message: nil, error_data: nil, validation_errors: nil,
      retry_after: nil, http_method: nil, path: nil, response_body: nil)
      @status = status
      @code = code
      @api_message = api_message
      @error_data = error_data
      @validation_errors = validation_errors
      @retry_after = retry_after
      @http_method = http_method
      @path = path
      @response_body = response_body
      super(build_message)
    end

    private

    def build_message
      text = +"proofage: "
      text << "#{@http_method} #{@path}: " if @http_method
      text << "HTTP #{@status}"
      text << " #{@code}" if @code && !@code.empty?
      text << ": #{@api_message}" if @api_message && !@api_message.empty?
      text
    end
  end

  # 400, such as IDEMPOTENCY_KEY_INVALID.
  class BadRequestError < APIError; end

  # 401: a missing or wrong key or signature, or a clock too far off (after the one resend).
  class AuthenticationError < APIError; end

  # 402, such as PAYMENT_METHOD_REQUIRED.
  class PaymentRequiredError < APIError; end

  # 403, such as TEST_WORKSPACE_ONLY or VERIFICATION_MISMATCH.
  class PermissionDeniedError < APIError; end

  # 404.
  class NotFoundError < APIError; end

  # 409, such as VERIFICATION_PROCESSING, ERASURE_IN_PROGRESS or IDEMPOTENCY_KEY_REUSED.
  class ConflictError < APIError; end

  # 422; {APIError#validation_errors} and {APIError#code} say what was wrong.
  class ValidationError < APIError; end

  # 429, after the retries ran out (or at once for REAUTH_RATE_LIMITED or a long Retry-After).
  class RateLimitError < APIError; end

  # Any 5xx.
  class ServerError < APIError; end

  # An answer the SDK cannot use: a 2xx that is not JSON or does not decode (+base_url+ most
  # likely points at a website, not the API), an empty body where one was promised, an
  # oversized body, or a redirect (never followed).
  class UnexpectedResponseError < APIError; end

  # A webhook that was refused: {#code} says which check failed and {#http_status} is the
  # status a receiver should answer (401, 400 for INVALID_PAYLOAD, 413 for PAYLOAD_TOO_LARGE,
  # 500 for CONFIGURATION_ERROR). The message never contains a key or a signature.
  class WebhookVerificationError < Error
    # @return [String] one of the Webhook::CODE_* constants
    attr_reader :code
    # @return [Integer] the status a receiver should answer
    attr_reader :http_status

    def initialize(code, message, http_status: 401)
      @code = code
      @http_status = http_status
      super("proofage webhook: #{code}: #{message}")
    end
  end

  # Reads the four error body shapes the API sends: {"error": {...}}, the flat
  # {"code", "message", ...}, Laravel's {"message", "errors"} and {"message"}.
  #
  # @api private
  module ErrorBody
    Parsed = Struct.new(:message, :data, :field_errors) do
      def code
        c = data && data["code"]
        c.is_a?(String) ? c : nil
      end
    end

    EMPTY = Parsed.new(nil, nil, nil).freeze

    module_function

    def parse(body)
      text = utf8(body)
      return EMPTY if text.nil? || text.empty?
      top = begin
        JSON.parse(text)
      rescue JSON::ParserError, EncodingError
        return EMPTY
      end
      return EMPTY unless top.is_a?(Hash)

      field_errors = field_errors(top["errors"])
      inner = top["error"]
      if inner.is_a?(Hash)
        message = inner["message"]
        return Parsed.new(message.is_a?(String) ? message : nil, inner, field_errors)
      end

      flat = top.except("errors")
      message = flat["message"]
      Parsed.new(message.is_a?(String) ? message : nil, flat.empty? ? nil : flat, field_errors)
    end

    def field_errors(value)
      return nil unless value.is_a?(Hash)
      out = {}
      value.each do |field, messages|
        return nil unless messages.is_a?(Array) && messages.all?(String)
        out[field] = messages
      end
      out
    end

    # The body as a valid UTF-8 String (invalid bytes dropped), or nil.
    def utf8(body)
      return nil if body.nil?
      text = body.dup.force_encoding(Encoding::UTF_8)
      text.valid_encoding? ? text : text.scrub("")
    end

    def snippet(body)
      text = utf8(body)
      return "" if text.nil?
      return text if text.length <= 200
      "#{text[0, 200]}..."
    end
  end
end
