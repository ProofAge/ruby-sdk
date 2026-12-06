# frozen_string_literal: true

# A raw Process.fork loop: the parent warms the pool, forks children that each make requests (one of
# them closes the client), and the parent's pooled connection must still work afterwards.
require_relative "support"

if RUBY_ENGINE == "jruby" || !Process.respond_to?(:fork)
  Harness.note(:skipped, "no fork on #{RUBY_ENGINE}")
  Harness.finish
end

ForkSupport.warm!
before = ForkSupport.idle_connections.map(&:object_id)
Harness.check("the parent has a warm pooled connection") { !before.empty? }

results = []
3.times do |round|
  readers = Array.new(4) do |i|
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      answers = Array.new(3) { ForkSupport.echo("child-#{round}-#{i}-#{Process.pid}") }
      ForkSupport.client.close if i.zero? # must not close the parent's sockets
      writer.write(JSON.generate(answers: answers, pid: Process.pid))
      writer.close
      exit!(0)
    end
    writer.close
    [pid, reader]
  end
  readers.each do |pid, reader|
    results << JSON.parse(reader.read)
    Process.wait(pid)
    reader.close
  end
end
Harness.check("12 children, each answer is its own request's") { results.size == 12 && results.all? { |r| r["answers"].all? { |sent, got| sent == got } } }
Harness.check("the children were other processes") { results.none? { |r| r["pid"] == Process.pid } }
state = ForkSupport.parent_state(before)
Harness.check("the parent's request after the children got its own answer") { state[:answer_ok] }
Harness.check("the parent's pooled connection is the same object, still started") { state[:same_connection] && state[:started] }
Harness.note(:forks, "raw")
Harness.finish
