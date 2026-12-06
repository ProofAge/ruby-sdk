# frozen_string_literal: true

# README "Hanami": an action (hanami-controller) and the mounted Rack app in hanami-router.
require_relative "check"
require "hanami/controller"
require "hanami/router"

EVENTS = []

class WebhookAction < Hanami::Action
  def handle(request, response)
    ProofAge::Webhook.verify_request!(request).tap { |event| EVENTS << event.verification_id }
    response.status = 200
  rescue ProofAge::WebhookVerificationError => e
    halt e.http_status
  end
end

Signed.configure!
router = Hanami::Router.new do
  post "/action", to: WebhookAction.new
  mount ProofAge::WebhookApp.new { |event| EVENTS << event.verification_id }, at: "/mounted"
end

Harness.note(:hanami_controller, Hanami::Action::VERSION) if defined?(Hanami::Action::VERSION)
Harness.note(:hanami_router, Hanami::Router::VERSION) if defined?(Hanami::Router::VERSION)
check_endpoint("Hanami action", router, "/action", EVENTS)
EVENTS.clear
check_endpoint("Hanami router with the mounted app", router, "/mounted", EVENTS)
Harness.finish
