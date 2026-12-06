# frozen_string_literal: true

# One client shared by fibers under the fiber scheduler (async): requests overlap, never share a
# connection, and every answer is the fiber's own.
require_relative "lib/harness"
require "async"
require "proofage"

class OverlapAdapter
  attr_reader :max_in_flight

  def initialize
    @inner = ProofAge::HTTP::NetHTTPAdapter.new
    @in_flight = 0
    @max_in_flight = 0
  end

  def call(request, &block)
    @in_flight += 1
    @max_in_flight = [@max_in_flight, @in_flight].max
    @inner.call(request, &block)
  ensure
    @in_flight -= 1
  end
end

adapter = OverlapAdapter.new
client = ProofAge::Client.new(adapter: adapter)
results = Sync do
  Array.new(40) do
    Async do
      marker = unique_marker("fib")
      [marker, client.verifications.create(external_id: marker).external_id]
    end
  end.map(&:wait)
end
Harness.check("40 fibers each got their own answer") { results.size == 40 && results.all? { |sent, got| sent == got } }
Harness.check("the requests overlapped under the scheduler") { adapter.max_in_flight > 1 }
Harness.note(:max_in_flight, adapter.max_in_flight)
Harness.note(:scheduler, Fiber.scheduler.class.name)
Harness.finish
