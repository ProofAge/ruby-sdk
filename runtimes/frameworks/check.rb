# frozen_string_literal: true

require_relative "../lib/harness"
require_relative "../lib/signed"
require "proofage"
begin
  require "rack/mock_request" # Rack 3
rescue LoadError
  require "rack/mock" # Rack 2
end

# Posts a signed and a forged delivery to a Rack app (a framework's full stack) and checks 200 / 401.
def check_endpoint(label, app, path, events = nil)
  Signed.configure!
  signed = Rack::MockRequest.env_for(path, method: "POST", input: Signed::BODY).merge(Signed.headers)
  forged = Rack::MockRequest.env_for(path, method: "POST", input: Signed::BODY).merge(Signed.headers(forged: true))
  tampered = Rack::MockRequest.env_for(path, method: "POST", input: Signed::BODY.sub("approved", "declined")).merge(Signed.headers)
  Harness.check("#{label}: a signed delivery answers 200") do
    status, = app.call(signed)
    status == 200 && (events.nil? || events.last == "0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b")
  end
  Harness.check("#{label}: a forged delivery answers 401") { app.call(forged).first == 401 }
  Harness.check("#{label}: a tampered body answers 401") { app.call(tampered).first == 401 }
  Harness.check("#{label}: nothing ran for the refused ones") { events.nil? || events.size == 1 }
end
