# frozen_string_literal: true

# README "Rails": a mounted ProofAge::WebhookApp and a controller, in a real Rails application.
require_relative "check"
require "rails"
require "action_controller/railtie"

EVENTS = []
EVENTS_CONTROLLER = []

class RuntimeApp < Rails::Application
  config.root = Dir.pwd
  config.eager_load = false
  config.secret_key_base = "runtime-secret-key-base"
  config.logger = Logger.new(nil)
  config.hosts.clear
  config.action_controller.allow_forgery_protection = true # so a missing exemption would answer 422
  config.session_store :cookie_store, key: "_runtime"
  routes.append do
    mount ProofAge::WebhookApp.new { |event| EVENTS << event.verification_id } => "/webhooks/proofage"
    post "/hooks/base", to: "proofage_base#create"
    post "/hooks/api", to: "proofage_api#create"
  end
end

# The README controller. ActionController::Base needs skip_forgery_protection; an API controller
# has no forgery protection at all.
module Recipe
  def create
    event = ProofAge::Webhook.verify!(request.raw_post, request.headers)
    return head :ok if event.data_updated?
    EVENTS_CONTROLLER << [event.verification_id, event.signature]
    head :ok
  rescue ProofAge::WebhookVerificationError => e
    head e.http_status
  end
end

class ProofageBaseController < ActionController::Base
  skip_forgery_protection
  include Recipe
end

class ProofageApiController < ActionController::API
  include Recipe
end

Signed.configure!
RuntimeApp.initialize!
Harness.note(:rails, Rails.version)
Harness.note(:rack, Rack.release)

check_endpoint("Rails mounted WebhookApp", Rails.application, "/webhooks/proofage", EVENTS)
%w[base api].each do |kind|
  EVENTS_CONTROLLER.clear
  app = Rails.application
  Signed.configure!
  signed = Rack::MockRequest.env_for("/hooks/#{kind}", method: "POST", input: Signed::BODY).merge(Signed.headers)
  forged = Rack::MockRequest.env_for("/hooks/#{kind}", method: "POST", input: Signed::BODY).merge(Signed.headers(forged: true))
  Harness.check("Rails #{kind} controller: signed answers 200") { app.call(signed).first == 200 && EVENTS_CONTROLLER.size == 1 }
  Harness.check("Rails #{kind} controller: forged answers 401") { app.call(forged).first == 401 && EVENTS_CONTROLLER.size == 1 }
  Harness.check("Rails #{kind} controller: the event carries the verified signature") do
    EVENTS_CONTROLLER.first[1] == signed["HTTP_X_HMAC_SIGNATURE"]
  end
end
Harness.finish
