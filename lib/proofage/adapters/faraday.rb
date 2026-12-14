# frozen_string_literal: true

begin
  require "faraday"
rescue LoadError
  raise LoadError, "proofage/adapters/faraday needs the faraday gem (2.x): add `gem \"faraday\"` to your Gemfile"
end

require "proofage"

module ProofAge
  module Adapters
    # An adapter on Faraday 2.x, for applications that already route their HTTP through it
    # (proxies, instrumentation, +net_http_persistent+). It is loaded only on request, and the
    # gem never declares Faraday as a dependency:
    #
    #   require "proofage/adapters/faraday"
    #   client = ProofAge::Client.new(adapter: ProofAge::Adapters::Faraday.new)
    #
    # It builds its **own** +Faraday::Connection+ with no middleware but the adapter, so no
    # caller middleware can retry, follow a redirect or raise on a status behind the SDK's
    # back. A pass-through +params_encoder+ makes Faraday send the query exactly as the SDK
    # signed it. "Never sent" is decided from +wrapped_exception+, never from the Faraday class
    # (+ConnectionFailed+ also wraps ECONNRESET and EPIPE). With +:net_http_persistent+ and
    # +:net_http+ the underlying connection's own resend is switched off (+max_retries = 0+);
    # any other Faraday adapter you pass must not retry either. After a fork the adapter builds
    # a new connection and leaves the parent's alone.
    #
    # Streaming uses +on_data+; an adapter that does not support it falls back to a buffered
    # body (the block then receives the whole body at once).
    class Faraday
      OPAQUE_QUERY_KEY = "__proofage_query__"

      # A +params_encoder+ that passes a pre-built query String through untouched.
      module QueryPassThrough
        module_function

        def encode(params)
          params[OPAQUE_QUERY_KEY].to_s
        end

        def decode(query)
          {OPAQUE_QUERY_KEY => query}
        end
      end

      # Extends a Net::HTTP::Persistent object: every connection it hands out refuses a body that
      # ends before its Content-Length. (The config block runs more than once; +extend+ is idempotent.)
      module StrictEof
        def connection_for(uri)
          super do |connection|
            connection.http.ignore_eof = false if connection.respond_to?(:http)
            yield connection
          end
        end
      end
      private_constant :StrictEof

      # @param adapter [Symbol] the Faraday adapter, such as +:net_http+ or +:net_http_persistent+
      # @param adapter_options [Hash] options for that adapter (+pool_size:+ and so on)
      # @param proxy [String, Hash, nil] a Faraday proxy option; default the environment's
      # @param ssl [Hash] Faraday SSL options
      def initialize(adapter: :net_http, adapter_options: {}, proxy: nil, ssl: {})
        @adapter_name = adapter
        @adapter_options = adapter_options
        @proxy = proxy
        @ssl = ssl
        @mutex = Mutex.new
        @pid = nil
        @connection = nil
      end

      # @param request [HTTP::Request]
      # @return [HTTP::Response]
      def call(request, &block)
        url, query = request.url.split("?", 2)
        buffer = String.new(encoding: Encoding::BINARY)
        handler = block && stream_handler(buffer, request.max_body_bytes, block)
        headers = request.headers
        # A body-less POST says so, as the default adapter does: some servers answer 411 without it.
        if request.body.nil? && %w[POST PUT PATCH].include?(request.verb.to_s.upcase)
          headers = headers.merge("Content-Length" => "0")
        end
        response = begin
          connection.run_request(request.verb.downcase.to_sym, url, request.body, headers) do |req|
            req.options.params_encoder = QueryPassThrough
            req.params[OPAQUE_QUERY_KEY] = query if query && !query.empty?
            req.options.open_timeout = request.open_timeout
            req.options.read_timeout = request.read_timeout
            req.options.write_timeout = request.write_timeout
            req.options.on_data = handler if handler
          end
        rescue HTTP::BlockFailure => failure
          raise failure.original # what the caller's block raised, unchanged (Faraday would call ENOSPC a network error)
        rescue ::Faraday::SSLError => e
          raise HTTP::Error, describe(e)
        rescue ::Faraday::Error => e
          wrapped = (e.respond_to?(:wrapped_exception) && e.wrapped_exception) || e
          # Only the connect phase proves that nothing was sent: Net::HTTP's message says which.
          raise HTTP::ConnectError, describe(e) if HTTP.never_sent?(wrapped)
          raise HTTP::TimeoutError, describe(e) if e.is_a?(::Faraday::TimeoutError) || wrapped.is_a?(::Timeout::Error)
          raise HTTP::Error, describe(e)
        end
        build_response(response, buffer, block, request.max_body_bytes)
      end

      private

      # Chunks of a 2xx go to the caller's block; anything else is buffered (capped).
      def stream_handler(buffer, limit, block)
        guarded = HTTP.guard_block(block)
        proc do |chunk, _size, env|
          status = env.respond_to?(:status) ? env.status : nil
          if status && (200..299).cover?(status)
            guarded.call(chunk.b) unless chunk.empty?
          else
            buffer << chunk
            # Only an error answer (a known non-2xx status) is capped.
            if status && limit && buffer.bytesize > limit
              raise HTTP::BodyTooLarge, "the body is larger than #{limit} bytes"
            end
          end
        end
      end

      def build_response(response, buffer, block, limit)
        headers = {}
        response.headers.each { |name, value| headers[name.to_s.downcase] = value.to_s }
        status = response.status.to_i
        body = (response.body.is_a?(String) ? response.body : "").b
        body = buffer if body.empty? && !buffer.empty?
        if block && (200..299).cover?(status)
          # An adapter without on_data support: hand over the buffered body at once.
          block.call(body) unless body.empty?
          body = nil
        elsif limit && body.bytesize > limit
          raise HTTP::BodyTooLarge, "the body is larger than #{limit} bytes"
        end
        HTTP::Response.new(status: status, headers: headers, body: body)
      end

      def describe(error)
        inner = error.wrapped_exception
        inner ? "#{inner.class}: #{inner.message}" : "#{error.class}: #{error.message}"
      end

      # One Faraday::Connection per process: a new pid means a forked child, which builds its
      # own and leaves the parent's sockets alone.
      def connection
        @mutex.synchronize do
          if @connection.nil? || @pid != Process.pid
            @connection = build_connection
            @pid = Process.pid
          end
          @connection
        end
      end

      # A body that ends before its Content-Length is an error, not a complete answer. Net::HTTP
      # has +ignore_eof+ on by default. Net::HTTP::Persistent only applies a truthy +ignore_eof+
      # to the connections it makes, so for it the setting is made on each connection it hands out.
      def configure_eof(http)
        if http.respond_to?(:connection_for)
          http.extend(StrictEof)
        elsif http.respond_to?(:ignore_eof=)
          http.ignore_eof = false
        end
      end

      # Builds the connection and its middleware app at once, under the mutex. Faraday builds the
      # app lazily (`RackBuilder#app` is `@app ||= ...`), so threads sharing a fresh connection
      # would race to build it; TruffleRuby 40.1 crashed with an internal error in that race.
      def build_connection
        no_retry = lambda do |http|
          http.max_retries = 0 if http.respond_to?(:max_retries=)
          configure_eof(http)
        end
        connection = ::Faraday.new(proxy: @proxy, ssl: @ssl) do |faraday|
          if @adapter_options.empty?
            faraday.adapter(@adapter_name, &no_retry)
          else
            faraday.adapter(@adapter_name, @adapter_options, &no_retry)
          end
        end
        connection.app
        connection
      end
    end
  end
end
