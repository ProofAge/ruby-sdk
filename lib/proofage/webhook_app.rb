# frozen_string_literal: true

module ProofAge
  # A Rack app that verifies each webhook delivery and hands the event to your block.
  #
  #   # config/routes.rb (Rails)
  #   mount ProofAge::WebhookApp.new { |event| ProcessProofAgeEvent.perform_later(event.to_h) } => "/webhooks/proofage"
  #
  # It answers the error's +http_status+ on a failed check (401, 400 for INVALID_PAYLOAD, 413
  # for an oversized body, 500 for a misconfiguration), 200 after the block returns, always
  # with an empty body, +content-type: text/plain+ and lower-case header names (valid on Rack 2
  # and 3). An exception from the block is re-raised, so the server answers 500 and the
  # framework's error reporter sees it (ProofAge then retries the delivery); with
  # +rescue_errors: true+ it is answered 500 and written to +env["rack.errors"]+ as class and
  # message only. It does not check the HTTP method. It needs no CSRF exemption when mounted
  # (it is not a controller).
  #
  # Keys and tolerance fall back to +ProofAge.configuration+ and then the environment
  # (+PROOFAGE_API_KEY+, +PROOFAGE_SECRET_KEY+, +PROOFAGE_WEBHOOK_TOLERANCE+).
  class WebhookApp
    # @param api_key [String, nil]
    # @param secret_key [String, nil]
    # @param tolerance [Numeric, nil] seconds, see {Webhook.resolve_tolerance}
    # @param max_body_bytes [Integer] a larger body is refused with 413 before any hashing
    # @param rescue_errors [Boolean] answer 500 for an exception from the block instead of raising it
    # @yieldparam event [WebhookEvent] a verified event
    # @yieldparam env [Hash] the Rack env
    # @raise [ArgumentError] without a block, or for a bad +tolerance+
    def initialize(api_key: nil, secret_key: nil, tolerance: nil, max_body_bytes: Webhook::DEFAULT_MAX_BODY_BYTES,
      rescue_errors: false, &handler)
      raise ArgumentError, "a block that receives the event is required" unless handler
      @api_key = api_key
      @signer = Credentials.present(secret_key) ? Signing.signer(secret_key) : nil
      @tolerance = tolerance.nil? ? nil : Webhook.resolve_tolerance(tolerance)
      @max_body_bytes = max_body_bytes
      @rescue_errors = rescue_errors
      @handler = handler
    end

    # @param env [Hash] the Rack env
    # @return [Array] a Rack response triplet
    def call(env)
      event = begin
        key, signer = Credentials.resolve(api_key: @api_key, signer: @signer)
        Webhook.verify_env!(env, key, signer, Webhook.resolve_tolerance(@tolerance), nil, @max_body_bytes)
      rescue WebhookVerificationError => e
        return respond(e.http_status)
      end

      begin
        @handler.call(event, env)
      rescue => e
        raise unless @rescue_errors
        errors = env["rack.errors"]
        errors&.puts("proofage webhook handler failed: #{e.class}: #{e.message}")
        return respond(500)
      end
      respond(200)
    end

    # Shows nothing about the keys.
    def inspect
      "#<#{self.class.name} max_body_bytes=#{@max_body_bytes} rescue_errors=#{@rescue_errors}>"
    end
    alias_method :to_s, :inspect

    private

    def respond(status)
      [status, {"content-type" => "text/plain", "content-length" => "0"}, []]
    end
  end
end
