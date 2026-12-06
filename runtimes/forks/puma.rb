# frozen_string_literal: true

# Puma clustered with preload_app! (2 workers x 5 threads), and with fork_worker (workers forked from
# a warm worker that has live request threads): every answer is the request's own, and the master's
# pooled connection still works after workers came and went.
#   PUMA_MODE=cluster|fork_worker
require_relative "support"
require "net/http"
require "socket"
require "tmpdir"

mode = ENV.fetch("PUMA_MODE", "cluster")
port = TCPServer.new("127.0.0.1", 0).then { |s| s.addr[1].tap { s.close } }
dir = Dir.mktmpdir
probe_file = File.join(dir, "probe.jsonl")
config = File.join(dir, "puma.rb")
File.write(config, <<~RUBY)
  require "#{File.expand_path("parent_probe", __dir__)}"
  bind "tcp://127.0.0.1:#{port}"
  workers 2
  threads 5, 5
  preload_app!
  #{"fork_worker" if mode == "fork_worker"}
  # The master runs this before every fork, the respawns included.
  before_fork { ParentProbe.watch!(#{probe_file.inspect}) }
  silence_single_worker_warning if respond_to?(:silence_single_worker_warning)
RUBY
log = File.join(dir, "puma.log")
pid = spawn("bundle", "exec", "puma", "-C", config, File.expand_path("server_app.ru", __dir__), out: log, err: log)

request = lambda do |marker|
  Net::HTTP.get(URI("http://127.0.0.1:#{port}/?marker=#{marker}"))
rescue SystemCallError, EOFError
  nil
end
begin
  up = false
  120.times do
    TCPSocket.new("127.0.0.1", port).close
    up = true
    break
  rescue SystemCallError
    sleep 0.5
  end
  Harness.check("puma started (#{mode})") { up }
  unless up
    warn File.read(log)[-3000..]
    Harness.finish
  end

  load_round = lambda do |label|
    pids = Queue.new
    wrong = Queue.new
    Array.new(10) do |t|
      Thread.new do
        8.times do |i|
          marker = "puma-#{label}-#{t}-#{i}-#{rand(1 << 30)}"
          answer = request.call(marker).to_s
          worker_pid, got = answer.split
          pids << worker_pid
          wrong << [marker, answer] unless got == marker
        end
      end
    end.each(&:join)
    [pids.size.times.map { pids.pop }.uniq, wrong.size]
  end

  workers, wrong = load_round.call("a")
  Harness.check("80 requests, each answered with its own marker") { wrong.zero? }
  Harness.check("two workers served them") { workers.size == 2 }

  if mode == "fork_worker"
    old = workers
    Process.kill("SIGURG", pid) # refork: new workers are forked from worker 0, which has request threads
    fresh = false
    60.times do
      sleep 0.5
      pids, = load_round.call("poll")
      if (pids - old).size >= 1 # worker 0 stays, the others are forked from it
        fresh = true
        break
      end
    end
    Harness.check("the workers were reforked from a worker") { fresh }
    workers, wrong = load_round.call("b")
    Harness.check("80 more requests after the refork, each its own") { wrong.zero? }
  else
    # Kill one worker: the master respawns it.
    Process.kill("KILL", workers.first.to_i)
    sleep 3
    _, wrong = load_round.call("b")
    Harness.check("80 requests after a worker was replaced, each its own") { wrong.zero? }
  end
  Harness.note(:worker_pids, workers.size)
ensure
  Process.kill("TERM", pid)
  Process.wait(pid)
end

lines = File.exist?(probe_file) ? File.readlines(probe_file).map { |l| JSON.parse(l) } : []
Harness.check("the master was probed before every fork (#{lines.size} probes)") { lines.size >= 2 }
Harness.check("the master's pooled connection survived the children and still answers") do
  lines.all? { |l| l["answer_ok"] && l["same_connection"] && l["started"] }
end
warn File.read(log)[-3000..] unless Harness.failures.empty?
Harness.note(:forks, "puma #{mode}")
Harness.finish
