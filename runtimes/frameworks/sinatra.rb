# frozen_string_literal: true

# README "Sinatra": the classic-style route, and the mounted Rack app behind Rack::Builder.
require_relative "check"
require "sinatra/base"

EVENTS = []

class Hook < Sinatra::Base
  set :host_authorization, {permitted_hosts: []} if respond_to?(:host_authorization)
  set :protection, false
  set :logging, false

  post "/webhooks/proofage" do
    event = ProofAge::Webhook.verify!(request.body.read, request.env)
    EVENTS << event.verification_id
    status 200
    ""
  rescue ProofAge::WebhookVerificationError => e
    halt e.http_status
  end
end

Signed.configure!
mounted = Rack::Builder.new do
  map("/mounted/webhooks/proofage") { run ProofAge::WebhookApp.new { |e| EVENTS << e.verification_id } }
end

Harness.note(:sinatra, Sinatra::VERSION)
Harness.note(:rack, Rack.release)
check_endpoint("Sinatra route", Hook, "/webhooks/proofage", EVENTS)
EVENTS.clear
check_endpoint("Sinatra with the mounted app", mounted, "/mounted/webhooks/proofage", EVENTS)
Harness.finish
