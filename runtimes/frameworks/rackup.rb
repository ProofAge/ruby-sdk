# frozen_string_literal: true

# README "Plain Rack": a config.ru run by `rackup` on a real server (puma), and real HTTP posts.
require_relative "../lib/harness"
require_relative "../lib/signed"
require "net/http"
require "socket"
require "rack"
require "tmpdir"

port = TCPServer.new("127.0.0.1", 0).then { |s| s.addr[1].tap { s.close } }
Dir.mktmpdir do |dir|
  File.write(File.join(dir, "config.ru"), <<~RU)
    require "proofage"
    ProofAge.configure { |c| c.api_key = #{Signed::API_KEY.inspect}; c.secret_key = #{Signed::SECRET.inspect} }
    run ProofAge::WebhookApp.new { |event, _env| $stderr.puts "event " + event.verification_id }
  RU
  log = File.join(dir, "rackup.log")
  pid = spawn("bundle", "exec", "rackup", "--host", "127.0.0.1", "--port", port.to_s, "-s", "puma", File.join(dir, "config.ru"),
    out: log, err: log)
  begin
    up = false
    60.times do
      TCPSocket.new("127.0.0.1", port).close
      up = true
      break
    rescue SystemCallError
      sleep 0.5
    end
    Harness.check("rackup started") { up }
    require "proofage"
    post = lambda do |forged|
      uri = URI("http://127.0.0.1:#{port}/")
      request = Net::HTTP::Post.new(uri, Signed.http_headers(forged: forged))
      request.body = Signed::BODY
      Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }.code
    end
    Harness.check("a signed delivery answers 200") { post.call(false) == "200" }
    Harness.check("a forged delivery answers 401") { post.call(true) == "401" }
    Harness.check("the app ran once") do
      sleep(0.3)
      File.read(log).scan("event 0192a3b4").size == 1
    end
    Harness.note(:rack, Rack.release)
  ensure
    Process.kill("TERM", pid)
    Process.wait(pid)
  end
end
Harness.finish
