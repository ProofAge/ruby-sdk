# frozen_string_literal: true

# Resque: the worker forks for every job; the parent (which warmed the pool) must still have its
# pooled connection afterwards.
require_relative "support"
require "resque"

Resque.redis = ENV.fetch("REDIS_URL")

class EchoJob
  @queue = :echo

  def self.perform(marker)
    _sent, got = ForkSupport.echo(marker)
    Resque.redis.set("echo:#{marker}", "#{Process.pid} #{got}")
  end
end

ForkSupport.warm!
before = ForkSupport.idle_connections.map(&:object_id)
markers = Array.new(8) { unique_marker("rq") }
markers.each { |m| Resque.enqueue(EchoJob, m) }
Resque::Worker.new(:echo).work(0) # drains the queue and returns

answers = markers.map { |m| Resque.redis.get("echo:#{m}").to_s.split }
Harness.check("8 jobs ran, each answered with its own marker") { answers.size == 8 && answers.zip(markers).all? { |(_pid, got), marker| got == marker } }
Harness.check("the jobs ran in forked children") { answers.all? { |pid, _| pid && pid.to_i != Process.pid } }
state = ForkSupport.parent_state(before)
Harness.check("the parent's request after the jobs got its own answer") { state[:answer_ok] }
Harness.check("the parent's pooled connection is the same object, still started") { state[:same_connection] && state[:started] }
Harness.note(:forks, "resque")
Harness.finish
