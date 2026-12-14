# frozen_string_literal: true

require "uri"

module ProofAge
  # The ProofAge API client. It is safe to share between threads and fibers: its only mutable
  # state is the clock offset (guarded by a Mutex) and the adapter's connection pool.
  #
  #   client = ProofAge::Client.new                      # keys from the environment
  #   client = ProofAge::Client.new(api_key: "pk_...", secret_key: "sk_...")
  #   created = client.verifications.create(external_id: "order-42")
  #   redirect_to created.url
  #
  # Every keyword falls back to its environment variable, then to the default. Units in the
  # environment differ from the keyword arguments, on purpose: +PROOFAGE_TIMEOUT+ is in
  # seconds and +PROOFAGE_RETRY_DELAY+ in milliseconds, as in the Laravel, PHP, Python and Go
  # SDKs, so one +.env+ serves them all (the Node SDK reads both in milliseconds). The
  # keywords +timeout:+ and +retry_delay:+ are seconds.
  class Client
    DEFAULT_BASE_URL = "https://api.proofage.net"
    DEFAULT_VERSION = "v1"
    DEFAULT_TIMEOUT = 30
    DEFAULT_RETRY_ATTEMPTS = 3
    DEFAULT_RETRY_DELAY = 1.0
    # The longest Retry-After, in seconds, a call waits for.
    DEFAULT_RETRY_AFTER_CAP = 60.0

    # @return [Resources::Workspace]
    attr_reader :workspace
    # @return [Resources::Verifications]
    attr_reader :verifications
    # @return [Resources::WebhookSubscriptions]
    attr_reader :webhook_subscriptions

    # @param api_key [String, nil] the workspace's public key (pk_...); env +PROOFAGE_API_KEY+. Required.
    # @param secret_key [String, nil] the workspace's secret key (sk_...); env +PROOFAGE_SECRET_KEY+.
    #   Required. It signs every request and is never sent, logged, printed or stored in an
    #   instance variable.
    # @param base_url [String, nil] the API origin; env +PROOFAGE_BASE_URL+; default
    #   https://api.proofage.net. A path prefix (a proxy) is allowed, and a trailing +/v1+ is
    #   stripped, so the servers entry of the OpenAPI document works as is.
    # @param version [String, nil] the API version in the path; env +PROOFAGE_VERSION+; default "v1"
    # @param timeout [Numeric, nil] seconds; env +PROOFAGE_TIMEOUT+ (seconds); default 30. It
    #   bounds each socket wait (the TCP connect and the TLS handshake get at most 10 s each), not
    #   the whole attempt.
    # @param retry_attempts [Integer, nil] the number of attempts; env +PROOFAGE_RETRY_ATTEMPTS+;
    #   default 3. 1 means no retries.
    # @param retry_delay [Numeric, nil] the base of the linear backoff in seconds (delay x
    #   attempt); env +PROOFAGE_RETRY_DELAY+ (milliseconds); default 1.0. 0 means no delay.
    # @param retry_after_cap [Numeric, nil] the longest +Retry-After+ in seconds a call waits for
    #   (a 429, or a 409 +IDEMPOTENCY_KEY_IN_PROGRESS+); a longer one is raised at once as the
    #   error, carrying the wait in +retry_after+. Env +PROOFAGE_RETRY_AFTER_CAP+ (seconds);
    #   default 60. 0 never waits. In code that serves a request, or in a job with a short
    #   timeout, lower it or rescue {RateLimitError}.
    # @param adapter [#call, nil] an HTTP adapter (see {HTTP}); default a {HTTP::NetHTTPAdapter}
    #   the client owns. A supplied adapter is the caller's responsibility, in a forked child too.
    # @param sdk_tokens [Array<String>] +name/version+ tokens of packages that wrap this SDK,
    #   outermost first, sent ahead of +ruby/<VERSION>+ in +X-ProofAge-Sdk+
    # @param user_agent [String, nil] replaces the default User-Agent (printable ASCII)
    # @param clock [#call, nil] returns the current Time; for tests
    # @param sleeper [#call, nil] +->(seconds) { ... }+ waits between attempts; for tests
    # @param signer [#call, nil] @api private
    # @raise [ConfigurationError] for a missing key, an invalid +base_url+, a bad +sdk_tokens+
    #   entry or +user_agent+, and an environment number that does not parse
    def initialize(api_key: nil, secret_key: nil, base_url: nil, version: nil, timeout: nil, retry_attempts: nil,
      retry_delay: nil, retry_after_cap: nil, adapter: nil, sdk_tokens: [], user_agent: nil, clock: nil, sleeper: nil, signer: nil)
      @api_key = first_present(api_key, ENV["PROOFAGE_API_KEY"])
      raise ConfigurationError, "the API key is required: set PROOFAGE_API_KEY or pass api_key:" unless @api_key
      signer ||= begin
        secret = first_present(secret_key, ENV["PROOFAGE_SECRET_KEY"])
        raise ConfigurationError, "the secret key is required: set PROOFAGE_SECRET_KEY or pass secret_key:" unless secret
        Signing.signer(secret)
      end

      @version = resolve_version(first_present(version, ENV["PROOFAGE_VERSION"], DEFAULT_VERSION))
      @base_url = normalize_base_url(first_present(base_url, ENV["PROOFAGE_BASE_URL"], DEFAULT_BASE_URL), @version)
      sdk_header = Identification.sdk_header(sdk_tokens)
      ua = Identification.user_agent(user_agent)

      @owned_adapter = adapter.nil?
      @adapter = adapter || HTTP::NetHTTPAdapter.new
      @transport = Transport.new(
        api_key: @api_key, signer: signer, base_url: @base_url, version: @version,
        timeout: resolve_timeout(timeout), retry_attempts: resolve_attempts(retry_attempts),
        retry_delay: resolve_delay(retry_delay), retry_after_cap: resolve_retry_after_cap(retry_after_cap), adapter: @adapter, sdk_header: sdk_header, user_agent: ua,
        clock: clock || -> { Time.now }, sleeper: sleeper || ->(seconds) { sleep(seconds) if seconds > 0 }
      )
      @workspace = Resources::Workspace.new(@transport)
      @verifications = Resources::Verifications.new(@transport)
      @webhook_subscriptions = Resources::WebhookSubscriptions.new(@transport)
    end

    # Sends any signed JSON request, for a field or an endpoint the SDK does not model yet.
    # It goes through the same transport, retries and errors as the typed methods.
    #
    #   client.request(:post, "verifications", body: {external_id: "x"})   # => Hash
    #   client.request(:get, "verifications", query: {"status" => "approved"})
    #
    # +endpoint+ is relative to +/{version}/+; the caller escapes path segments. An endpoint
    # containing +?+, +#+, a backslash, a control character, a space, a +.+ or +..+ segment
    # raises ArgumentError (pass the query as +query:+). So does a query key that is all digits
    # or contains +.+, a space, +[+ or +]+: the server (Symfony) re-normalises such keys (numeric
    # keys sort numerically, the others are rewritten), so the signature would not match. The
    # typed methods never send such keys.
    #
    # @param verb [Symbol, String] the HTTP method
    # @param endpoint [String]
    # @param query [Hash, nil] normalised and signed
    # @param body [Hash, Array, nil] encoded as JSON (HTML characters are not escaped); an empty
    #   Hash or nil sends no body
    # @param idempotency_key [String, nil] 1 to 255 printable ASCII characters; makes the call
    #   retry like a GET
    # @return [Hash, Array, nil] the parsed JSON (String keys), or nil for an empty 2xx body
    def request(verb, endpoint, query: nil, body: nil, idempotency_key: nil)
      method = verb.to_s.strip.upcase(:ascii)
      raise ArgumentError, "the HTTP method is required" if method.empty?
      endpoint = Paths.check_endpoint(endpoint)
      (query || {}).each_key { |key| Paths.check_query_key(key) }
      unless body.nil? || body.is_a?(Hash) || body.is_a?(Array)
        raise ArgumentError, "body: must be a Hash or an Array (it is encoded as JSON)"
      end
      call = @transport.json_call(method, endpoint, query: query, body: body, idempotency_key: idempotency_key)
      @transport.run(call, expect: :any)
    end

    # Closes the connections of an adapter this client owns. A supplied adapter is left to its
    # owner. The client stays usable: the next request opens a new connection.
    def close
      @adapter.close if @owned_adapter && @adapter.respond_to?(:close)
      nil
    end

    # Shows the base URL, the version and the first 8 characters of the API key; the secret
    # key is never shown.
    def inspect
      "#<#{self.class.name} base_url=#{@base_url} version=#{@version} api_key=#{ProofAge.describe_api_key(@api_key)}>"
    end
    alias_method :to_s, :inspect

    def pretty_print(printer)
      printer.text(inspect)
    end

    private

    def first_present(*values)
      values.each do |value|
        next if value.nil?
        text = value.to_s
        return text unless text.empty?
      end
      nil
    end

    def resolve_version(raw)
      version = raw.to_s.gsub(%r{\A/+|/+\z}, "")
      unless version.match?(/\A[A-Za-z0-9._-]+\z/) && !Paths.dot_segment?(version)
        raise ConfigurationError, "invalid version: must be a path segment such as v1 " \
          "(letters, digits, '.', '_' and '-')"
      end
      version
    end

    # Reduces the base URL to the API origin plus any proxy path prefix, without the version:
    # a trailing /{version}, as in the OpenAPI servers entry, is stripped.
    def normalize_base_url(raw, version)
      uri = begin
        URI.parse(raw.to_s)
      rescue URI::InvalidURIError
        nil
      end
      unless uri.is_a?(URI::HTTP) && uri.host && !uri.host.empty?
        raise ConfigurationError, "invalid base_url: expected the API origin as an absolute http(s) URL, " \
          "e.g. https://api.proofage.net (without /#{version})"
      end
      if uri.query || raw.to_s.include?("?") || uri.fragment || raw.to_s.include?("#")
        raise ConfigurationError, "invalid base_url: must not carry a query string or fragment"
      end
      raise ConfigurationError, "invalid base_url: must not carry credentials" if uri.userinfo
      path = uri.path.sub(%r{/+\z}, "")
      path = path.delete_suffix("/#{version}")
      authority = uri.host
      authority = "#{authority}:#{uri.port}" if uri.port != uri.default_port
      "#{uri.scheme}://#{authority}#{path}"
    end

    def resolve_timeout(value)
      if value.nil?
        env = ENV["PROOFAGE_TIMEOUT"].to_s.strip
        return DEFAULT_TIMEOUT if env.empty?
        number = parse_env_integer(env, "PROOFAGE_TIMEOUT", "a positive whole number of seconds")
        raise ConfigurationError, "invalid timeout: PROOFAGE_TIMEOUT must be a positive whole number of seconds" if number <= 0
        return number
      end
      unless value.is_a?(Numeric) && !value.is_a?(Complex) && value.to_f.finite? && value.to_f > 0
        raise ConfigurationError, "invalid timeout: must be a positive number of seconds"
      end
      value
    end

    def resolve_attempts(value)
      if value.nil?
        env = ENV["PROOFAGE_RETRY_ATTEMPTS"].to_s.strip
        return DEFAULT_RETRY_ATTEMPTS if env.empty?
        number = parse_env_integer(env, "PROOFAGE_RETRY_ATTEMPTS", "a whole number of 1 or more")
        raise ConfigurationError, "invalid retry_attempts: PROOFAGE_RETRY_ATTEMPTS must be 1 or more" if number < 1
        return number
      end
      raise ConfigurationError, "invalid retry_attempts: must be a whole number of 1 or more" unless value.is_a?(Integer) && value >= 1
      value
    end

    def resolve_delay(value)
      if value.nil?
        env = ENV["PROOFAGE_RETRY_DELAY"].to_s.strip
        return DEFAULT_RETRY_DELAY if env.empty?
        number = parse_env_integer(env, "PROOFAGE_RETRY_DELAY", "a whole number of milliseconds")
        raise ConfigurationError, "invalid retry_delay: PROOFAGE_RETRY_DELAY must be a whole number of milliseconds" if number < 0
        return number / 1000.0
      end
      unless value.is_a?(Numeric) && !value.is_a?(Complex) && value.to_f.finite? && value.to_f >= 0
        raise ConfigurationError, "invalid retry_delay: must be a number of seconds, 0 or more"
      end
      value
    end

    def resolve_retry_after_cap(value)
      if value.nil?
        env = ENV["PROOFAGE_RETRY_AFTER_CAP"].to_s.strip
        return DEFAULT_RETRY_AFTER_CAP if env.empty?
        number = begin
          Float(env)
        rescue ArgumentError
          raise ConfigurationError, "invalid PROOFAGE_RETRY_AFTER_CAP: expected a number of seconds, 0 or more"
        end
        unless number.finite? && number >= 0
          raise ConfigurationError, "invalid PROOFAGE_RETRY_AFTER_CAP: expected a number of seconds, 0 or more"
        end
        return number
      end
      unless value.is_a?(Numeric) && !value.is_a?(Complex) && value.to_f.finite? && value.to_f >= 0
        raise ConfigurationError, "invalid retry_after_cap: must be a number of seconds, 0 or more"
      end
      value.to_f
    end

    def parse_env_integer(text, name, expectation)
      Integer(text, 10)
    rescue ArgumentError
      raise ConfigurationError, "invalid #{name}: expected #{expectation}"
    end
  end

  # Path-segment helpers shared by the client and the resources.
  #
  # @api private
  module Paths
    module_function

    # A "." or ".." segment, plain or percent-encoded, which a server or proxy would resolve
    # to another path.
    def dot_segment?(segment)
      decoded = segment.to_s.b.gsub(/%2e/in, ".")
      decoded == "." || decoded == ".."
    end

    # Validates and escapes an ID for use as one path segment.
    #
    # @raise [ArgumentError] for a nil or empty ID, or a dot segment
    def id(value, label)
      text = value.to_s
      raise ArgumentError, "the #{label} is required" if value.nil? || text.empty?
      raise ArgumentError, "the #{label} must not be a . or .. path segment" if dot_segment?(text)
      Signing.raw_url_encode(text)
    end

    # Refuses a query key that the server would normalise differently from how it is signed here.
    def check_query_key(key)
      text = key.to_s
      return unless text.match?(/\A[0-9]+\z/) || text.match?(/[. \[\]]/)
      raise ArgumentError, "query key #{text.inspect}: a key that is all digits or contains '.', a space, '[' or ']' " \
        "is normalised differently by the server, so it would be signed wrong"
    end

    # Refuses an endpoint that would sign something other than what is sent. Returns the
    # endpoint without leading slashes.
    def check_endpoint(raw)
      raise ArgumentError, "endpoint: must be a String" unless raw.is_a?(String)
      endpoint = raw.sub(%r{\A/+}, "")
      bytes = endpoint.b
      if bytes.match?(/[?#\\]/n)
        raise ArgumentError, "endpoint: must not contain ?, # or a backslash: pass the query as query:"
      end
      if bytes.match?(/[\x00-\x20\x7F]/n)
        raise ArgumentError, "endpoint: must not contain spaces or control characters: escape each path segment"
      end
      raise ArgumentError, "endpoint: must not contain a . or .. path segment" if bytes.split("/", -1).any? { |s| dot_segment?(s) }
      unless bytes.match?(%r{\A(?:[A-Za-z0-9\-._~!$&'()*+,;=:@/]|%\h\h)*\z}n)
        raise ArgumentError, "endpoint: is not in escaped path form: percent-encode each path segment " \
          "(ProofAge::Signing.raw_url_encode)"
      end
      endpoint
    end
  end
end
