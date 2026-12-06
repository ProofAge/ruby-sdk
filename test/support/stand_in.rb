# frozen_string_literal: true

require "json"
require "net/http"
require "timeout"

# Starts test/stand-in/stand-in.mjs as a child process (Node is on every CI runner) and talks to
# its control endpoints.
class StandIn
  SCRIPT = File.expand_path("../stand-in/stand-in.mjs", __dir__)
  API_KEY = "pk_test_standin"
  SECRET_KEY = "sk_test_standin"
  VERIFICATION_ID = "0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b"

  attr_reader :port, :prefix

  def self.available?
    system("node", "--version", out: File::NULL, err: File::NULL) ? true : false
  rescue SystemCallError
    false
  end

  def self.shared
    @shared ||= start.tap { |server| at_exit { server.stop } }
  end

  def self.start(prefix: nil)
    new(prefix).tap(&:start)
  end

  def initialize(prefix = nil)
    @prefix = prefix
  end

  def start
    args = ["node", SCRIPT, "--port", "0"]
    args += ["--prefix", @prefix] if @prefix
    @io = IO.popen(args, err: [:child, :out])
    line = Timeout.timeout(20) { @io.gets }
    raise "the stand-in did not start: #{line.inspect}" unless line.to_s.start_with?("listening ")
    @port = line.split.last.to_i
    self
  end

  def stop
    return unless @io
    Process.kill("TERM", @io.pid)
    @io.close
  rescue SystemCallError, IOError
    nil
  ensure
    @io = nil
  end

  def base_url
    "http://127.0.0.1:#{port}#{prefix}"
  end

  def reset
    post_control("/__reset", {})
  end

  # Queues canned answers. Each is {match:, status:, body:, headers:, before_auth:, count:}.
  def inject(*answers)
    payload = answers.map do |a|
      {match: a[:match], status: a[:status], body: a[:body], headers: a[:headers], beforeAuth: a[:before_auth], count: a[:count]}.compact
    end
    post_control("/__inject", payload)
  end

  # Sets the server's clock this many seconds ahead of the real one.
  def clock_offset(seconds)
    post_control("/__clock", {offsetSeconds: seconds})
  end

  def log
    JSON.parse(Net::HTTP.get(URI("http://127.0.0.1:#{port}/__log")))
  end

  def accepted
    log.select { |entry| entry["verdict"] == "accepted" }
  end

  def refused
    log.reject { |entry| %w[accepted].include?(entry["verdict"]) || entry["verdict"].to_s.start_with?("injected") }
  end

  private

  def post_control(path, payload)
    uri = URI("http://127.0.0.1:#{port}#{path}")
    request = Net::HTTP::Post.new(uri, "Content-Type" => "application/json")
    request.body = JSON.generate(payload)
    Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }
  end
end
