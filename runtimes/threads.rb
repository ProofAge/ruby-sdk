# frozen_string_literal: true

# 50 threads x 20 requests on one client: every answer must belong to its own request.
require_relative "lib/harness"
require "proofage"

client = ProofAge::Client.new
wrong = Queue.new
errors = Queue.new
threads = Array.new(50) do |t|
  Thread.new do
    20.times do |i|
      marker = "thr-#{t}-#{i}-#{rand(1 << 30)}"
      begin
        created = client.verifications.create(external_id: marker)
        wrong << [marker, created.external_id] unless created.external_id == marker
        client.workspace.get if i % 5 == 0
      rescue => e
        errors << "#{e.class}: #{e.message[0, 200]}"
      end
    end
  end
end
threads.each(&:join)
Harness.check("1000 creates, every answer is the caller's own") { wrong.empty? }
Harness.check("no error") { errors.empty? || (raise errors.pop) }
Harness.note(:threads, 50)
Harness.finish
