# frozen_string_literal: true

module ProofAge
  # The settings of the global client (+ProofAge.configure+) and the default keys of the
  # webhook helpers. The secret key is never stored in an instance variable: it lives only in
  # a signing closure, so +instance_values+, +as_json+, YAML and Marshal never see it.
  class Configuration
    attr_accessor :api_key, :base_url, :version, :timeout, :retry_attempts, :retry_delay, :retry_after_cap, :adapter, :sdk_tokens,
      :user_agent, :clock

    def initialize
      @sdk_tokens = []
      @secret_signer = nil
    end

    # Sets the secret key (a String). It is kept only behind a closure; there is no reader.
    def secret_key=(value)
      @secret_signer = (value.nil? || value.to_s.empty?) ? nil : Signing.signer(value)
    end

    # @api private
    # @return [#call, nil] +->(message) { hex_hmac }+
    attr_reader :secret_signer

    # @api private
    def client_options
      {
        api_key: api_key, signer: secret_signer, base_url: base_url, version: version, timeout: timeout,
        retry_attempts: retry_attempts, retry_delay: retry_delay, retry_after_cap: retry_after_cap, adapter: adapter, sdk_tokens: sdk_tokens,
        user_agent: user_agent, clock: clock
      }
    end

    def inspect
      "#<#{self.class.name} api_key=#{ProofAge.describe_api_key(api_key)} base_url=#{base_url.inspect} " \
        "secret_key=#{@secret_signer ? "***" : "nil"}>"
    end
    alias_method :to_s, :inspect

    def pretty_print(printer)
      printer.text(inspect)
    end
  end

  # Resolves the keys of the webhook helpers (and of nothing else; {Client.new} reads the
  # environment only): an explicit value, then +ProofAge.configuration+, then the environment.
  #
  # @api private
  module Credentials
    module_function

    # @return [Array(String, #call)] the API key (nil when unset) and the signer (nil when unset)
    def resolve(api_key: nil, secret_key: nil, signer: nil)
      key = present(api_key) || present(ProofAge.configuration.api_key) || present(ENV["PROOFAGE_API_KEY"])
      sign = signer
      sign ||= Signing.signer(secret_key) if present(secret_key)
      sign ||= ProofAge.configuration.secret_signer
      sign ||= Signing.signer(ENV["PROOFAGE_SECRET_KEY"]) if present(ENV["PROOFAGE_SECRET_KEY"])
      [key, sign]
    end

    def present(value)
      return nil if value.nil?
      text = value.to_s
      text.empty? ? nil : text
    end
  end
end
