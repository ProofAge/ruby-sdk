# frozen_string_literal: true

require "net/http"
require "uri"
require "openssl"
require "zlib"

module ProofAge
  module HTTP
    # The default adapter, on the standard library's Net::HTTP, with a small keep-alive pool
    # and a fork guard.
    #
    # - **Pool.** Idle started +Net::HTTP+ objects, keyed by origin and proxy, up to 8, in an
    #   Array guarded by a Mutex. A connection is checked out for one request at a time, so it
    #   is never shared by two threads or fibers, and checked back in only after a clean, fully
    #   read response. There is no cap on connections checked out at once.
    # - **Check-in is decided in +ensure+.** A connection goes back only when the body was read
    #   completely; any other exit (an exception, +break+, +throw+, +Thread#raise+,
    #   +Timeout.timeout+) closes it. A half-read connection can never serve another request.
    # - **No hidden resend.** Net::HTTP's own retry is off (+max_retries = 0+): the SDK owns
    #   every resend.
    # - **Exact bytes.** The request target is the path and query of the URL String, as given.
    # - **Proxy.** The proxy is resolved with +URI#find_proxy+ (https_proxy, http_proxy,
    #   no_proxy); +Net::HTTP.new(host, port)+ alone ignores +https_proxy+.
    # - **Fork guard.** The pool remembers +Process.pid+. In a forked child it drops the
    #   inherited idle connections without calling +finish+: +finish+ on an SSL socket sends a
    #   TLS close_notify on the socket the parent still uses.
    class NetHTTPAdapter
      MAX_IDLE = 8

      # An idle or checked-out connection.
      Connection = Struct.new(:http, :key, :pid, :used_at)
      private_constant :Connection

      TRANSPORT_FAILURES = [
        IOError, SystemCallError, SocketError, EOFError, Net::ProtocolError, Net::HTTPBadResponse,
        OpenSSL::SSL::SSLError, Zlib::Error, Timeout::Error
      ].freeze
      private_constant :TRANSPORT_FAILURES

      def initialize
        @mutex = Mutex.new
        @idle = []
        @pid = Process.pid
      end

      # Sends the request. With a block, the chunks of a 2xx body are yielded as they arrive
      # and the Response has a nil body; an error answer is always buffered.
      #
      # @param request [HTTP::Request]
      # @return [HTTP::Response]
      def call(request, &block)
        uri = URI.parse(request.url)
        connection = checkout(uri, request)
        keep = false
        begin
          response = perform(connection.http, request, uri, &HTTP.guard_block(block))
          # Only a fully read answer on a connection the server did not close goes back.
          keep = !response.headers["connection"].to_s.downcase.include?("close")
          response
        rescue HTTP::BlockFailure => failure
          raise failure.original # what the caller's block raised, unchanged; the ensure closes the connection
        ensure
          keep ? checkin(connection) : discard(connection)
        end
      end

      # Closes the idle connections. In a process other than the pool's, the inherited
      # connections are dropped without +finish+.
      def close
        idle = @mutex.synchronize do
          taken = @idle
          @idle = []
          fork_reset_needed = @pid != Process.pid
          @pid = Process.pid
          fork_reset_needed ? [] : taken
        end
        idle.each { |connection| finish(connection.http) }
        nil
      end

      private

      def perform(http, request, uri)
        net_request = build_request(request, uri)
        http.read_timeout = request.read_timeout
        http.write_timeout = request.write_timeout
        status = nil
        headers = nil
        body = nil
        http.request(net_request) do |res|
          status = res.code.to_i
          headers = {}
          res.each_header { |name, value| headers[name.downcase] = value }
          if block_given? && (200..299).cover?(status)
            res.read_body { |chunk| yield chunk }
          else
            body = read_capped(res, request.max_body_bytes)
          end
        end
        HTTP::Response.new(status: status, headers: headers, body: body)
      rescue HTTP::Error
        raise
      rescue *TRANSPORT_FAILURES => e
        # Net::HTTP reconnects by itself when it finds an idle connection closed: a failure of that
        # connect carries the "Failed to open TCP connection" evidence and is still never sent.
        raise_transport_failure(e)
      end

      def raise_transport_failure(error)
        message = "#{error.class}: #{error.message}"
        raise HTTP::ConnectError, message if HTTP.never_sent?(error)
        raise HTTP::TimeoutError, message if error.is_a?(Timeout::Error)
        raise HTTP::Error, message
      end

      def read_capped(res, limit)
        buffer = String.new(encoding: Encoding::BINARY)
        res.read_body do |chunk|
          buffer << chunk
          raise HTTP::BodyTooLarge, "the body is larger than #{limit} bytes" if limit && buffer.bytesize > limit
        end
        buffer
      end

      def build_request(request, uri)
        verb = request.verb.to_s.upcase
        body = request.body
        target = request_target(request.url)
        net_request = Net::HTTPGenericRequest.new(verb, !body.nil?, verb != "HEAD", target)
        request.headers.each { |name, value| net_request[name] = value.to_s }
        if body
          net_request.body = body
        elsif %w[POST PUT PATCH].include?(verb)
          # A body-less POST: say so, so Net::HTTP neither injects a form Content-Type nor warns.
          net_request["Content-Length"] = "0"
        end
        net_request
      end

      # The path and query of the URL, exactly as given.
      def request_target(url)
        target = url.sub(%r{\A[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*}, "")
        target = "/#{target}" if target.empty? || target.start_with?("?")
        target
      end

      def key_for(uri, proxy)
        [uri.scheme, uri.host, uri.port, proxy && [proxy.host, proxy.port, proxy.user, proxy.password]]
      end

      def checkout(uri, request)
        proxy = uri.find_proxy
        key = key_for(uri, proxy)
        expired = []
        found = nil
        @mutex.synchronize do
          reset_for_fork_locked
          now = monotonic
          @idle.reject! do |connection|
            stale = now - connection.used_at > keep_alive_limit(connection)
            expired << connection if stale
            stale
          end
          index = @idle.rindex { |connection| connection.key == key }
          found = @idle.delete_at(index) if index
        end
        expired.each { |connection| finish(connection.http) }
        return found if found

        open_connection(uri, proxy, key, request)
      end

      def keep_alive_limit(connection)
        connection.http.keep_alive_timeout.to_f
      end

      def open_connection(uri, proxy, key, request)
        http = if proxy
          # URI#find_proxy leaves the credentials of http://us%40er:p%40ss@proxy percent-encoded.
          ::Net::HTTP.new(uri.hostname, uri.port, proxy.hostname, proxy.port, decode_userinfo(proxy.user),
            decode_userinfo(proxy.password))
        else
          ::Net::HTTP.new(uri.hostname, uri.port, nil)
        end
        http.use_ssl = (uri.scheme == "https")
        http.max_retries = 0
        # By default Net::HTTP takes a body that ends before its Content-Length for a complete
        # one; a truncated download must be an error.
        http.ignore_eof = false
        http.open_timeout = request.open_timeout
        http.read_timeout = request.read_timeout
        http.write_timeout = request.write_timeout
        begin
          http.start
        rescue *TRANSPORT_FAILURES, Net::OpenTimeout => e
          raise_transport_failure(e)
        end
        Connection.new(http, key, Process.pid, monotonic)
      end

      def decode_userinfo(text)
        return nil if text.nil?
        text.b.gsub(/%\h\h/) { |escape| [escape[1, 2].hex].pack("C") }.force_encoding(Encoding::UTF_8)
      end

      def checkin(connection)
        extra = nil
        @mutex.synchronize do
          reset_for_fork_locked
          if connection.pid != Process.pid
            # Checked out in another process (the parent's copy of it): drop without finish.
            nil
          else
            connection.used_at = monotonic
            if @idle.size >= MAX_IDLE
              extra = connection
            else
              @idle << connection
            end
          end
        end
        finish(extra.http) if extra
      end

      # Closes a connection that is not going back. In a forked child, a connection opened by
      # the parent is only dropped.
      def discard(connection)
        finish(connection.http) if connection.pid == Process.pid
      end

      def finish(http)
        http.finish if http.started?
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
        nil
      end

      # In a forked child, forget the inherited idle connections without closing them.
      def reset_for_fork_locked
        return if @pid == Process.pid
        @idle = []
        @pid = Process.pid
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
