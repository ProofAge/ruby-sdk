# frozen_string_literal: true

require "json"
require "stringio"

# Shared by the runtime scenarios: counts checks, collects failures and prints the one JSON
# line that run.sh greps for. Everything here uses the standard library only.
module Harness
  @checks = 0
  @failures = []
  @extra = {}

  class << self
    attr_reader :checks, :failures

    def target
      ENV.fetch("SCENARIO_TARGET", "unknown")
    end

    # Records one check; the block's value must be truthy.
    def check(name)
      @checks += 1
      ok = begin
        yield
      rescue Exception => e # standard:disable Lint/RescueException
        @failures << "#{name}: #{e.class}: #{e.message.to_s[0, 300]}"
        return false
      end
      @failures << "#{name}: returned #{ok.inspect[0, 120]}" unless ok
      ok ? true : false
    end

    def expect_raises(name, klass)
      check(name) do
        yield
        false
      rescue klass
        true
      end
    end

    def note(key, value)
      @extra[key] = value
    end

    # Prints the result line and exits non-zero on any failure.
    def finish
      info = {
        target: target, ruby: RUBY_VERSION, engine: RUBY_ENGINE, platform: RUBY_PLATFORM,
        sdk: (defined?(ProofAge::VERSION) ? ProofAge::VERSION : nil)
      }.merge(@extra)
      if @failures.empty?
        puts JSON.generate(info.merge(ok: true, checks: @checks))
        exit 0
      end
      @failures.each { |failure| warn "FAILED #{failure}" }
      puts JSON.generate(info.merge(ok: false, checks: @checks, failures: @failures.first(10)))
      exit 1
    end
  end
end

# A marker that is different for every request of every process.
def unique_marker(label = "m")
  "#{label}-#{Process.pid}-#{Thread.current.object_id}-#{rand(1 << 40).to_s(36)}"
end
