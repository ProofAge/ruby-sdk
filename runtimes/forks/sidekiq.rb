# frozen_string_literal: true

# Sidekiq: 5 threads share one client inside the server process.
require_relative "support"
require "sidekiq"
require "sidekiq/api"
require "tmpdir"

redis_config = {url: ENV.fetch("REDIS_URL")}
Sidekiq.configure_client { |c| c.redis = redis_config }

if ENV["SIDEKIQ_ROLE"] == "server"
  # Loaded by the sidekiq process (-r this file).
  class EchoWorker
    include Sidekiq::Job

    def perform(marker)
      _sent, got = ForkSupport.echo(marker)
      Sidekiq.redis { |r| r.set("echo:#{marker}", got) }
    end
  end
  ForkSupport.warm!
else
  require "net/http"
  server_env = {"SIDEKIQ_ROLE" => "server"}
  log = File.join(Dir.mktmpdir, "sidekiq.log")
  pid = spawn(server_env, "bundle", "exec", "sidekiq", "-r", File.expand_path(__FILE__), "-c", "5", "-q", "default", "-v", out: log, err: log)
  markers = Array.new(30) { unique_marker("sq") }
  begin
    Sidekiq::Client.push_bulk("class" => "EchoWorker", "args" => markers.zip)
    results = {}
    120.times do
      markers.each { |m| results[m] ||= Sidekiq.redis { |r| r.get("echo:#{m}") } }
      break if results.values.all?
      sleep 0.5
    end
    Harness.check("30 jobs on 5 threads, each answered with its own marker") { markers.all? { |m| results[m] == m } }
  ensure
    Process.kill("TERM", pid)
    Process.wait(pid)
  end
  warn File.read(log)[-6000..] unless Harness.failures.empty?
  Harness.note(:forks, "sidekiq")
  Harness.finish
end
