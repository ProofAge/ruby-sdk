# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

# Warnings are errors in the suite (for the SDK's own code and tests; gems are left alone).
Warning[:deprecated] = true
module StrictWarnings
  OWN = [File.expand_path("../lib", __dir__), File.expand_path(__dir__)].freeze

  def warn(message, category: nil, **)
    if OWN.any? { |dir| message.start_with?(dir) }
      raise "Ruby warning in the SDK or its tests: #{message}"
    end
    super
  end
end
Warning.singleton_class.prepend(StrictWarnings)

require "minitest/autorun"
require "stringio"
require "tempfile"
require "proofage"

module TestSupport
  API_KEY = "pk_test_unit_0123456789"
  SECRET = "sk_test_unit_secret_0123456789"
  STANDARD_DIR = File.expand_path("sdk-standard", __dir__)

  # A clock the tests move by hand; the sleeper advances it, so retries see time pass.
  class FakeClock
    attr_reader :sleeps

    def initialize(start = Time.at(1_800_000_000))
      @now = start
      @sleeps = []
      @mutex = Mutex.new
    end

    def call
      @mutex.synchronize { @now }
    end

    def advance(seconds)
      @mutex.synchronize { @now += seconds }
    end

    def sleeper
      ->(seconds) {
        @mutex.synchronize { @sleeps << seconds }
        advance(seconds)
      }
    end

    def to_proc
      method(:call).to_proc
    end
  end

  # An adapter that plays a script: each entry is a Response, an Exception to raise, or a
  # Proc that takes the request and returns one of those.
  class FakeAdapter
    attr_reader :requests

    def initialize(*script, &default)
      @script = script
      @default = default
      @requests = []
      @mutex = Mutex.new
    end

    def call(request, &block)
      entry = @mutex.synchronize do
        @requests << request
        @script.empty? ? @default : @script.shift
      end
      raise "FakeAdapter: no answer left for #{request.verb} #{request.url}" if entry.nil?
      entry = entry.call(request) if entry.respond_to?(:call)
      raise entry if entry.is_a?(Exception)
      if block && entry.status.between?(200, 299) && entry.body
        block.call(entry.body)
        return ProofAge::HTTP::Response.new(status: entry.status, headers: entry.headers, body: nil)
      end
      entry
    end

    def timestamps
      @requests.map { |r| r.headers["X-Timestamp"].to_i }
    end
  end

  def response(status, body = nil, headers = {})
    payload = if body.nil?
      nil
    else
      (body.is_a?(String) ? body : JSON.generate(body))
    end
    h = {"content-type" => "application/json"}.merge(headers)
    ProofAge::HTTP::Response.new(status: status, headers: h, body: payload&.b)
  end

  def build_client(adapter, clock: FakeClock.new, **options)
    ProofAge::Client.new(
      api_key: API_KEY, secret_key: SECRET, adapter: adapter, clock: clock.to_proc, sleeper: clock.sleeper,
      **options
    )
  end

  def verification_json(overrides = {})
    {
      "id" => "0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b", "external_id" => "order-42", "external_metadata" => {"plan" => "pro"},
      "redirect_url" => nil, "status" => "approved", "reason" => nil,
      "duplicate_check" => {"checked" => true, "duplicate_count" => 0, "duplicates" => []},
      "erasure" => nil, "consent_accepted_at" => "2026-12-06T10:00:00+00:00",
      "created_at" => "2026-12-06T09:59:00+00:00", "updated_at" => "2026-12-06T10:00:00+00:00"
    }.merge(overrides)
  end

  def vectors
    @vectors ||= JSON.parse(File.read(File.join(STANDARD_DIR, "fixtures", "hmac-vectors.json")))
  end

  # Compares as bytes: the canonical strings are binary.
  def assert_bytes_equal(expected, actual, message = nil)
    assert_equal expected.b, actual.b, message
  end

  # Runs a block that starts child Ruby processes that need no gem: the parent's Bundler setup
  # (RUBYOPT=-rbundler/setup) would only add noise on stderr, such as a second Bundler loading.
  def without_bundler(&block)
    defined?(Bundler) ? Bundler.with_unbundled_env(&block) : yield
  end

  # Deletions run before assignments: on Windows environment names are case-insensitive, so
  # {"http_proxy" => url, "HTTP_PROXY" => nil} would otherwise delete the value just set.
  def with_env(vars)
    saved = vars.keys.to_h { |k| [k, ENV[k]] }
    apply_env(vars)
    yield
  ensure
    apply_env(saved) if saved
  end

  def apply_env(vars)
    vars.each { |k, v| ENV.delete(k) if v.nil? }
    vars.each { |k, v| ENV[k] = v unless v.nil? }
  end
end

class Minitest::Test
  include TestSupport

  def teardown
    ProofAge.reset!
    super
  end
end
