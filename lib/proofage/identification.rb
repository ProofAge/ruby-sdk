# frozen_string_literal: true

module ProofAge
  # The two identification headers every ProofAge client sends. Neither is signed.
  #
  # @api private
  module Identification
    HEADER_NAME = "X-ProofAge-Sdk"
    OWN_TOKEN = "ruby"

    # One "<name>/<version>" token: printable ASCII, no spaces, exactly one slash, both sides
    # non-empty. It is the shape every ProofAge SDK sends, so the API can split the header on
    # single spaces.
    TOKEN = %r{\A[\x21-\x2E\x30-\x7E]+/[\x21-\x2E\x30-\x7E]+\z}n
    PRINTABLE = /\A[\x20-\x7E]*\z/n
    private_constant :TOKEN, :PRINTABLE

    module_function

    # The X-ProofAge-Sdk value: the wrapper tokens, outermost first, then "ruby/<VERSION>". A
    # wrapper token named ruby (any case) is dropped, so the SDK's own token can never be
    # replaced, repeated or moved out of last place.
    #
    # @param wrapper_tokens [Array<String>]
    # @raise [ConfigurationError] for an entry that is not "name/version" in printable ASCII
    def sdk_header(wrapper_tokens)
      list = wrapper_tokens.nil? ? [] : Array(wrapper_tokens)
      tokens = []
      list.each do |token|
        unless token.is_a?(String) && token.b.match?(TOKEN)
          raise ConfigurationError,
            "invalid sdk_tokens entry #{token.inspect}: expected \"<name>/<version>\" in printable ASCII " \
            'with no spaces, e.g. "shopify-app/1.4.0"'
        end
        tokens << token unless token.split("/", 2).first.casecmp?(OWN_TOKEN)
      end
      tokens << "#{OWN_TOKEN}/#{VERSION}"
      tokens.join(" ")
    end

    # The caller's User-Agent, checked once at construction, or the default.
    def user_agent(custom)
      return default_user_agent if custom.nil? || (custom.is_a?(String) && custom.strip.empty?)
      unless custom.is_a?(String) && custom.b.match?(PRINTABLE)
        raise ConfigurationError, "invalid user_agent: use printable ASCII only, with no line breaks"
      end
      custom
    end

    # "ProofAge-Ruby/<VERSION> (Ruby <RUBY_VERSION>; <RUBY_ENGINE>)".
    def default_user_agent
      "ProofAge-Ruby/#{VERSION} (Ruby #{clean(RUBY_VERSION)}; #{clean(RUBY_ENGINE)})"
    end

    # Reduces a value to [A-Za-z0-9.+_-], at most 32 characters.
    def clean(value)
      value.to_s.gsub(/[^A-Za-z0-9.+_-]/, "")[0, 32]
    end
  end
end
