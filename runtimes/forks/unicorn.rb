# frozen_string_literal: true

# Unicorn: 2 workers forked from a master that warmed the pool (preload_app).
require_relative "support"
require "net/http"
require "socket"
require "tmpdir"

port = TCPServer.new("127.0.0.1", 0).then { |s| s.addr[1].tap { s.close } }
dir = Dir.mktmpdir
probe_file = File.join(dir, "probe.jsonl")
config = File.join(dir, "unicorn.rb")
File.write(config, <<~RUBY)
  require "#{File.expand_path("parent_probe", __dir__)}"
  worker_processes 2
  preload_app true
  listen "127.0.0.1:#{port}"
  pid #{File.join(dir, "unicorn.pid").inspect}
  before_fork { |_server, _worker| ParentProbe.watch!(#{probe_file.inspect}) }
RUBY
log = File.join(dir, "unicorn.log")
pid = spawn("bundle", "exec", "unicorn", "-c", config, File.expand_path("server_app.ru", __dir__), out: log, err: log)
begin
  up = false
  120.times do
    TCPSocket.new("127.0.0.1", port).close
    up = true
    break
  rescue SystemCallError
    sleep 0.5
  end
  Harness.check("unicorn started") { up }
  unless up
    warn File.read(log)[-3000..]
    Harness.finish
  end
  round = lambda do |label|
    pids = Queue.new
    wrong = Queue.new
    Array.new(8) do |t|
      Thread.new do
        8.times do |i|
          marker = "uni-#{label}-#{t}-#{i}-#{rand(1 << 30)}"
          worker_pid, got = Net::HTTP.get(URI("http://127.0.0.1:#{port}/?marker=#{marker}")).split
          pids << worker_pid
          wrong << marker unless got == marker
        end
      end
    end.each(&:join)
    [pids.size.times.map { pids.pop }.uniq, wrong.size]
  end
  workers, wrong = round.call("a")
  Harness.check("64 requests, each answered with its own marker") { wrong.zero? }
  Harness.check("two workers served them") { workers.size == 2 }
  Process.kill("QUIT", workers.first.to_i) # the master reaps it and forks a new one (the master's probe thread keeps checking its connection)
  sleep 3
  _, wrong = round.call("b")
  Harness.check("64 requests after a worker was replaced, each its own") { wrong.zero? }
ensure
  Process.kill("QUIT", pid)
  Process.wait(pid)
end
lines = File.exist?(probe_file) ? File.readlines(probe_file).map { |l| JSON.parse(l) } : []
Harness.check("the master was probed before every fork (#{lines.size} probes)") { lines.size >= 2 }
Harness.check("the master's pooled connection survived the children and still answers") do
  lines.all? { |l| l["answer_ok"] && l["same_connection"] && l["started"] }
end
warn File.read(log)[-3000..] unless Harness.failures.empty?
Harness.note(:forks, "unicorn")
Harness.finish
