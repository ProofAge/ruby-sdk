# frozen_string_literal: true

require "securerandom"

module ProofAge
  module Resources
    # Manages webhook subscriptions (REST hooks): URLs that receive the decision webhooks in
    # addition to the workspace webhook URL set in the console. Subscribe when an automation is
    # turned on and delete the subscription when it is turned off. A workspace can have up to 50.
    #
    # Each delivery has the workspace webhook's body and headers, signed with the secret key
    # that created the subscription while that key exists, then with the active secret key. A
    # delivery answered with 410 Gone deletes the subscription.
    class WebhookSubscriptions
      # @api private
      def initialize(transport)
        @transport = transport
      end

      # Subscribes +url+ to the decision webhooks (POST /v1/webhook-subscriptions), optionally
      # only for some +statuses+. Without +include_document_data+ the deliveries leave out
      # +document+, +fingerprint_signals+ and +manual_moderation.performed_by+.
      #
      # A 51st subscription raises a {ValidationError} with code +WEBHOOK_SUBSCRIPTION_LIMIT+.
      # It sends an +Idempotency-Key+ (a fresh UUID unless +idempotency_key:+ is given), so a
      # 5xx, a timeout or a dropped connection is retried without creating a second
      # subscription.
      #
      # @param url [String] a public http(s) URL (at most 2048 characters); private, local and
      #   cloud-metadata addresses are refused
      # @param statuses [Array<String>, nil] any of approved, declined, resubmission_requested,
      #   abandoned, expired, review; nil or empty means every decision status
      # @param include_document_data [Boolean, nil] API default false
      # @param idempotency_key [String, nil] 1 to 255 printable ASCII characters
      # @return [WebhookSubscription]
      def create(url:, statuses: nil, include_document_data: nil, idempotency_key: nil)
        body = {url: url, statuses: statuses, include_document_data: include_document_data}
        call = @transport.json_call("POST", "webhook-subscriptions", body: body,
          idempotency_key: idempotency_key || SecureRandom.uuid)
        WebhookSubscription.new(@transport.run(call))
      end

      # Returns every subscription of the workspace, newest first (GET /v1/webhook-subscriptions).
      #
      # @return [WebhookSubscriptionList]
      def list
        WebhookSubscriptionList.new(@transport.run(@transport.json_call("GET", "webhook-subscriptions")))
      end

      # Removes a subscription; deliveries already queued for it are not sent
      # (DELETE /v1/webhook-subscriptions/{id}, which answers 204 No Content). An unknown ID
      # raises a {NotFoundError}. Retried like a POST: on a 429 or a connection that was never
      # made, never on a 5xx.
      #
      # @param id [String]
      # @return [nil]
      def delete(id)
        segment = Paths.id(id, "subscription ID")
        @transport.run(@transport.json_call("DELETE", "webhook-subscriptions/#{segment}"), expect: :none)
        nil
      end
    end
  end
end
