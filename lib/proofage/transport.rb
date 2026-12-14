# frozen_string_literal: true

require "securerandom"
require "time"

module ProofAge
  # The attempt loop: signs every attempt anew, sends it through the adapter, retries only
  # where a repeat cannot duplicate work, learns the server's clock and maps failures to the
  # public errors. A port of the Go SDK's +transport.go+ (and Node's +sendWithRetry+).
  #
  # A Transport is safe to share between threads and fibers: its only mutable state is the
  # clock offset, guarded by a Mutex.
  #
  # @api private
  class Transport
    # Added to a wait for the next second, because a timer can wake early.
    SECOND_WAIT_MARGIN = 0.05
    # How much of a JSON or error answer is read.
    MAX_RESPONSE_BYTES = 32 * 1024 * 1024
    # How much of a download's error answer is read.
    MAX_ERROR_BYTES = 1024 * 1024
    MAX_CONNECT_TIMEOUT = 10.0
    DOWNLOAD_ACCEPT = "application/json, */*;q=0.8"

    CODE_IDEMPOTENCY_IN_PROGRESS = "IDEMPOTENCY_KEY_IN_PROGRESS"
    CODE_TIMESTAMP_OUT_OF_RANGE = "TIMESTAMP_OUT_OF_RANGE"
    CODE_REPLAYED_REQUEST = "REPLAYED_REQUEST"
    CODE_RATE_LIMIT = "RATE_LIMIT"
    CODE_REAUTH_RATE_LIMITED = "REAUTH_RATE_LIMITED"

    # One prepared request: everything but the timestamp and signature, which are made per
    # attempt. +endpoint+ is relative to /{version}/ with its path segments already escaped,
    # +query+ is normalised and signed as sent, +body+ is a binary String (the raw JSON, or the
    # whole multipart body) or nil.
    Call = Struct.new(:method, :endpoint, :query, :body, :content_type, :multipart, :fields, :file_hashes,
      :idempotency_key, :accept) do
      def read?
        %w[GET HEAD].include?(method)
      end
    end

    attr_reader :version

    # @param signer [#call] +->(message) { hex_hmac }+
    # @param sleeper [#call] +->(seconds) { ... }+, replaced by tests
    # @param clock [#call] returns a Time
    # @param retry_after_cap [Numeric] the longest Retry-After (seconds) a call waits for; a
    #   longer one is raised at once
    def initialize(api_key:, signer:, base_url:, version:, timeout:, retry_attempts:, retry_delay:, adapter:,
      sdk_header:, user_agent:, clock:, sleeper:, retry_after_cap: Client::DEFAULT_RETRY_AFTER_CAP)
      @api_key = api_key
      @signer = signer
      @base_url = base_url
      @version = version
      @timeout = timeout.to_f
      @retry_attempts = retry_attempts
      @retry_delay = retry_delay.to_f
      @retry_after_cap = retry_after_cap.to_f
      @adapter = adapter
      @sdk_header = sdk_header
      @user_agent = user_agent
      @clock = clock
      @sleeper = sleeper
      @offset_mutex = Mutex.new
      @offset_ms = 0
    end

    # Builds a JSON (or body-less) call.
    def json_call(method, endpoint, query: nil, body: nil, idempotency_key: nil)
      raw = Signing.encode_json_body(body)
      Call.new(
        method: method.to_s.upcase(:ascii), endpoint: endpoint, query: Signing.query_string(query),
        body: raw&.b, content_type: raw ? "application/json" : nil, multipart: false,
        idempotency_key: idempotency_key, accept: "application/json"
      )
    end

    # Sends a call and decodes the 2xx body.
    #
    # @param expect [Symbol] +:object+ (a JSON object is promised), +:none+ (no body is expected,
    #   but a non-empty one must still be JSON) or +:any+
    # @return [Hash, Object, nil]
    def run(call, expect: :object)
      key = call.idempotency_key
      if key && !valid_idempotency_key?(key)
        raise ArgumentError, "idempotency_key must be 1 to 255 printable ASCII characters (no spaces)"
      end
      decode(call, send_call(call), expect)
    end

    # Fetches a binary endpoint without decoding it. Chunks of a 2xx body go to the block as
    # they arrive (nothing is buffered); without a block the body is returned as a String. An
    # HTTP status is never retried (a download usually runs from a queue whose own backoff owns
    # the wait); only the clock-skew resend applies.
    #
    # @return [String, nil] the body, or nil when a block took it
    def download(endpoint, &block)
      call = Call.new(method: "GET", endpoint: endpoint, query: "", multipart: false, accept: DOWNLOAD_ACCEPT)
      buffer = block ? nil : String.new(encoding: Encoding::BINARY)
      sink = block || ->(chunk) { buffer << chunk }
      skew_resent = false
      loop do
        response = begin
          @adapter.call(build_request(call, timestamp, max_body: MAX_ERROR_BYTES), &sink)
        rescue HTTP::BodyTooLarge => e
          raise unexpected(call, nil, "the error answer is larger than 1 MiB"), cause: e
        rescue HTTP::TimeoutError => e
          raise transport_error(call, e, TimeoutError), cause: e
        rescue HTTP::Error => e
          raise transport_error(call, e, TransportError), cause: e
        end
        response = normalize(response)
        return buffer if (200..299).cover?(response.status)

        if !skew_resent && learn_clock_offset(response.status, response.headers, response.body)
          skew_resent = true
          next
        end
        retry_after = (response.status == 429) ? parse_retry_after(response.headers) : nil
        raise api_error(call, response, retry_after)
      end
    end

    private

    def valid_idempotency_key?(key)
      key.is_a?(String) && key.bytesize.between?(1, 255) && key.b.match?(/\A[\x21-\x7E]+\z/n)
    end

    def path(call)
      "/#{@version}/#{call.endpoint}"
    end

    def now_ms
      time = @clock.call
      (time.to_f * 1000).floor + @offset_mutex.synchronize { @offset_ms }
    end

    # The (offset) clock in whole Unix seconds.
    def current_second
      now_ms / 1000
    end

    def timestamp
      current_second.to_s
    end

    # Waits until the clock is in a different whole second than +previous+, the second of the
    # attempt just made. A signature covers whole seconds, so a re-attempt of the same request
    # in the same second would repeat it and be refused as a replay. The wait carries a margin
    # and the clock is checked again, a bounded number of times, in case a test clock does not
    # advance.
    def until_new_second(previous)
      10.times do
        return if current_second != previous
        before = @clock.call
        ms = now_ms
        @sleeper.call(((1000 - (ms % 1000)) / 1000.0) + SECOND_WAIT_MARGIN)
        # The clock did not move at all (a frozen test clock): waiting again cannot help.
        return if @clock.call == before
      end
    end

    def build_request(call, ts, max_body: MAX_RESPONSE_BYTES)
      url = "#{@base_url}#{path(call)}"
      url = "#{url}?#{call.query}" unless call.query.nil? || call.query.empty?
      message = if call.multipart
        Signing.canonical_multipart(call.method, path(call), call.query, call.fields, call.file_hashes, ts)
      else
        Signing.canonical_json(call.method, path(call), call.query, call.body, ts)
      end
      headers = {
        "X-ProofAge-Sdk" => @sdk_header,
        "User-Agent" => @user_agent,
        "Accept" => call.accept,
        "X-API-Key" => @api_key,
        "X-Timestamp" => ts,
        "X-HMAC-Signature" => @signer.call(message)
      }
      headers["Idempotency-Key"] = call.idempotency_key if call.idempotency_key
      headers["Content-Type"] = call.content_type if call.content_type && call.body
      HTTP::Request.new(
        verb: call.method, url: url, headers: headers, body: call.body,
        open_timeout: [MAX_CONNECT_TIMEOUT, @timeout].min, read_timeout: @timeout, write_timeout: @timeout,
        max_body_bytes: max_body
      )
    end

    # Lower-cases header names, as the adapter contract promises but a custom adapter may not.
    def normalize(response)
      headers = {}
      (response.headers || {}).each { |name, value| headers[name.to_s.downcase] = value.is_a?(Array) ? value.join(", ") : value.to_s }
      HTTP::Response.new(status: response.status.to_i, headers: headers, body: response.body)
    end

    # Learns the server's clock from a 401 TIMESTAMP_OUT_OF_RANGE with a parseable Date
    # header and reports that the request is worth sending once more.
    def learn_clock_offset(status, headers, body)
      return false unless status == 401 && ErrorBody.parse(body).code == CODE_TIMESTAMP_OUT_OF_RANGE
      date = headers["date"]
      return false if date.nil? || date.strip.empty?
      server = begin
        Time.httpdate(date)
      rescue ArgumentError
        return false
      end
      local_ms = (@clock.call.to_f * 1000).floor
      @offset_mutex.synchronize { @offset_ms = (server.to_f * 1000).floor - local_ms }
      true
    end

    # Retry-After as seconds (delta-seconds or an HTTP date), or nil.
    def parse_retry_after(headers)
      value = headers["retry-after"].to_s.strip
      return nil if value.empty?
      if value.match?(/\A[0-9]+(?:\.[0-9]+)?\z/)
        seconds = value.to_f
        return seconds if seconds < 1e9
      end
      begin
        [Time.httpdate(value) - @clock.call, 0.0].max
      rescue ArgumentError
        nil
      end
    end

    # Builds the public error for an adapter failure; the caller raises it with +cause:+.
    def transport_error(call, cause, klass)
      inner = cause.cause
      text = inner ? "#{inner.class}: #{inner.message}" : cause.message
      klass.new("proofage: #{call.method} #{path(call)}: #{text}")
    end

    def unexpected(call, response, message)
      APIError.from_response(
        http_method: call.method, path: path(call), status: response ? response.status : 200,
        body: response&.body, message: message, unexpected: true
      )
    end

    def api_error(call, response, retry_after)
      status = response.status
      # A 429 that clears over 24 hours carries no wait, whatever a proxy added.
      retry_after = nil if status == 429 && ErrorBody.parse(response.body).code == CODE_REAUTH_RATE_LIMITED
      redirect = status >= 300 && status < 400
      message = if redirect
        "unexpected redirect (HTTP #{status}) to #{response.headers["location"].to_s.inspect}: " \
          "redirects are not followed; check that base_url is the API origin, e.g. https://api.proofage.net"
      end
      APIError.from_response(
        http_method: call.method, path: path(call), status: status, body: response.body,
        retry_after: retry_after, message: message, unexpected: status < 400
      )
    end

    # Sends a request, retrying only where a repeat cannot duplicate work on the server:
    #
    # - GET and HEAD: retried on 408, 429, 5xx, timeouts and transport errors.
    # - A call that carries an Idempotency-Key: retried like a GET, and also on 409
    #   IDEMPOTENCY_KEY_IN_PROGRESS (honouring Retry-After). Every attempt sends the same key.
    # - Any other call: retried on 429 and on transport errors raised before the request was
    #   sent (DNS failure, connection refused or timed out). A 5xx, a timeout or a dropped
    #   connection may mean the server already acted, so those are raised.
    #
    # A non-GET answered 401 REPLAYED_REQUEST was never processed (two identical requests signed
    # in the same second collide): it waits for the next whole second, is signed again and sent
    # once more, whatever retry_attempts says. A 401 TIMESTAMP_OUT_OF_RANGE teaches the client
    # the server's clock and is resent once. Neither resend counts against retry_attempts.
    #
    # Every attempt is stamped and signed anew. A 429 waits for its Retry-After when it is at
    # most +retry_after_cap+ (a longer one is raised at once), else for the linear backoff;
    # REAUTH_RATE_LIMITED is raised at once, as waiting does not clear it.
    def send_call(call)
      max = [@retry_attempts, 1].max
      idempotent = !call.idempotency_key.nil? || call.read?
      replay_resent = skew_resent = false
      previous_second = nil
      attempt = 0

      loop do
        last = attempt >= max - 1
        backoff = @retry_delay * (attempt + 1)
        # Every re-attempt of a non-GET request, whatever the reason, signs in a new second.
        until_new_second(previous_second) if previous_second && !call.read?
        ts = timestamp
        previous_second = ts.to_i

        failure = nil
        never_sent = false
        response = nil
        begin
          response = normalize(@adapter.call(build_request(call, ts)))
          if response.body && response.body.bytesize > MAX_RESPONSE_BYTES
            raise HTTP::BodyTooLarge, "response body is larger than 32 MiB"
          end
        rescue HTTP::BodyTooLarge => e
          raise unexpected(call, nil, "the response body is larger than 32 MiB: base_url most likely does not " \
            "point at the API"), cause: e
        rescue HTTP::ConnectError => e
          failure = e
          never_sent = true
        rescue HTTP::Error => e
          failure = e
        end

        if failure
          if (idempotent || never_sent) && !last
            @sleeper.call(backoff)
            attempt += 1
            next
          end
          raise transport_error(call, failure, failure.is_a?(HTTP::TimeoutError) ? TimeoutError : TransportError),
            cause: failure
        end

        return response if (200..299).cover?(response.status)

        code = ErrorBody.parse(response.body).code

        # Two different calls with byte-identical requests signed in the same second share a
        # signature, and the API refuses the second as a replay before processing it.
        if response.status == 401 && !call.read? && !replay_resent && code == CODE_REPLAYED_REQUEST
          replay_resent = true
          next
        end
        # The host's clock is off by more than the API's window: learn the offset from the
        # answer's Date header and send once more with the corrected time.
        if !skew_resent && learn_clock_offset(response.status, response.headers, response.body)
          skew_resent = true
          next
        end

        in_progress = !call.idempotency_key.nil? && response.status == 409 && code == CODE_IDEMPOTENCY_IN_PROGRESS
        retry_after = (response.status == 429 || in_progress) ? parse_retry_after(response.headers) : nil

        if in_progress && !last && (retry_after.nil? || retry_after <= @retry_after_cap)
          @sleeper.call(retry_after || backoff)
          attempt += 1
          next
        end

        retryable_status = if idempotent
          [408, 429].include?(response.status) || (500..599).cover?(response.status)
        else
          response.status == 429
        end
        if retryable_status && !last && (response.status != 429 || retryable_429?(retry_after, code))
          @sleeper.call(retry_after || backoff)
          attempt += 1
          next
        end

        raise api_error(call, response, retry_after)
      end
    end

    # Whether a 429 is worth repeating. One that names Retry-After is, when the wait is within
    # the cap; one that does not is, with the backoff. REAUTH_RATE_LIMITED clears over 24 hours,
    # so it never is.
    def retryable_429?(retry_after, code)
      return false if code == CODE_REAUTH_RATE_LIMITED
      retry_after.nil? || retry_after <= @retry_after_cap
    end

    def decode(call, response, expect)
      text = response.body.to_s
      if text.strip.empty?
        return nil unless expect == :object
        raise unexpected(call, response, "the API answered HTTP #{response.status} with an empty body where JSON was expected")
      end
      parsed = begin
        JSON.parse(text.dup.force_encoding(Encoding::UTF_8))
      rescue JSON::ParserError, EncodingError
        raise unexpected(
          call, response,
          "expected a JSON response but got HTTP #{response.status} with a non-JSON body " \
          "(Content-Type: #{response.headers["content-type"].to_s.inspect}). " \
          "Check that base_url is the API origin, e.g. https://api.proofage.net"
        )
      end
      return nil if expect == :none
      if expect == :object && !parsed.is_a?(Hash)
        raise unexpected(call, response, "the response is not a JSON object")
      end
      parsed
    end
  end
end
