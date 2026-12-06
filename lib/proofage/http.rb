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
    # (a larger answer must raise {BodyTooLarge}). When the adapter is called with a block (a
    # download), it yields the chunks of a 2xx body to the block instead of buffering them.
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

    # Wraps an exception that the caller's streaming block raised, so that no rescue list of an HTTP
    # library (Errno::ENOSPC and IOError are network errors to Net::HTTP and to Faraday's adapters)
    # can turn it into a transport failure. It is not a StandardError on purpose. An adapter
    # catches it where its own request code ends, discards the connection and re-raises
    # {#original} unchanged.
    class BlockFailure < Exception # standard:disable Lint/InheritException
      # @return [Exception] what the block raised
      attr_reader :original

      def initialize(original)
        @original = original
        super("the block raised #{original.class}")
      end
    end

    # Returns a block that runs +block+ and wraps whatever it raises in {BlockFailure}, or nil.
    def self.guard_block(block)
      return nil unless block
      lambda do |chunk|
        block.call(chunk)
      rescue Exception => e # standard:disable Lint/RescueException
        raise BlockFailure.new(e)
      end
    end

    # Failures that happen only while a connection is being made, so the request certainly did
    # not leave: DNS failure (+SocketError+, which +Socket::ResolutionError+ subclasses on 3.3+;
    # never name the subclass, 3.2 lacks it), a refused connection, an unreachable host or
    # network, an address that cannot be assigned.
    NEVER_SENT_ERRORS = [
      SocketError, Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EADDRNOTAVAIL
    ].freeze

    # Whether +error+ proves that nothing was sent: one of {NEVER_SENT_ERRORS} or a
    # +Net::OpenTimeout+, **and** raised by the TCP connect. Net::HTTP re-raises everything the TCP
    # connect raises (refused, DNS, unreachable, timed out) with a message that starts "Failed to
    # open TCP connection to host:port (...)" (the text in the parentheses differs between Ruby
    # versions and engines). The same classes raised later (EHOSTUNREACH on a write, a bare
    # +Net::OpenTimeout+ from the TLS handshake, which a server may have seen) lack that prefix and
    # never count. A TLS failure is never "never sent".
    def self.never_sent?(error)
      return false unless NEVER_SENT_ERRORS.any? { |klass| error.is_a?(klass) } || error.is_a?(Net::OpenTimeout)
      error.message.to_s.start_with?("Failed to open TCP connection")
    end
  end
end
