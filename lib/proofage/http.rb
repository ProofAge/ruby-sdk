# frozen_string_literal: true

require "net/http"

module ProofAge
  # The seam between the SDK and an HTTP library. An adapter is any object that answers
  # +call(request)+ with a {Response} (see the contract in AGENTS.md and the README).
  module HTTP
    # One HTTP request, already signed.
    #
    # +url+ is a String that the adapter must send byte for byte (no re-encoding of the path or
    # the query): the signature covers exactly these bytes. +body+ is a binary String or nil.
    # The timeouts are Floats in seconds; +max_body_bytes+ caps the body the adapter buffers
    # (a larger answer must raise {BodyTooLarge}); +streaming+ is true for a download, where the
    # adapter yields the chunks of a 2xx body to its block instead of buffering them.
    Request = Struct.new(:verb, :url, :headers, :body, :open_timeout, :read_timeout, :write_timeout,
      :max_body_bytes)

    # The answer. +status+ is an Integer, +headers+ a Hash with lower-case String keys and
    # String values, +body+ a binary String (nil when the 2xx body went to a block).
    Response = Struct.new(:status, :headers, :body)

    # Anything an adapter could not complete. Set the original exception as +cause+.
    class Error < StandardError; end

    # The request certainly did not leave the machine (DNS failure, connection refused, host or
    # network unreachable, a TCP connect timeout). A TLS failure is never a ConnectError.
    class ConnectError < Error; end

    # A wait exceeded its timeout after the connection was open (or during the TLS handshake).
    class TimeoutError < Error; end

    # The answer is larger than {Request#max_body_bytes}.
    class BodyTooLarge < Error; end

    # Failures that happen only while a connection is being made, so the request certainly did
    # not leave: DNS failure (+SocketError+, which +Socket::ResolutionError+ subclasses on 3.3+;
    # never name the subclass, 3.2 lacks it), a refused connection, an unreachable host or
    # network, an address that cannot be assigned.
    NEVER_SENT_ERRORS = [
      SocketError, Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EADDRNOTAVAIL
    ].freeze

    # Whether +error+, raised while a connection was being made, proves that nothing was sent:
    # one of {NEVER_SENT_ERRORS}, or the TCP connect timing out. Net::HTTP raises
    # +Net::OpenTimeout+ for the TCP connect, with a message that starts "Failed to open TCP
    # connection to host:port (...)" (the text in the parentheses differs between Ruby versions
    # and engines), and for the TLS handshake, with the bare message "Net::OpenTimeout". Over
    # https only the first counts, because a server may have seen the handshake. A TLS failure
    # is never "never sent".
    #
    # @param https [Boolean] whether the connection is TLS
    def self.never_sent?(error, https:)
      return true if NEVER_SENT_ERRORS.any? { |klass| error.is_a?(klass) }
      return false unless error.is_a?(Net::OpenTimeout)
      !https || error.message.to_s.start_with?("Failed to open TCP connection")
    end
  end
end
