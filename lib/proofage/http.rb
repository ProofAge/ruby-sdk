# frozen_string_literal: true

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
      :max_body_bytes, keyword_init: true)

    # The answer. +status+ is an Integer, +headers+ a Hash with lower-case String keys and
    # String values, +body+ a binary String (nil when the 2xx body went to a block).
    Response = Struct.new(:status, :headers, :body, keyword_init: true)

    # Anything an adapter could not complete. Set the original exception as +cause+.
    class Error < StandardError; end

    # The request certainly did not leave the machine (DNS failure, connection refused, host or
    # network unreachable, a TCP connect timeout). A TLS failure is never a ConnectError.
    class ConnectError < Error; end

    # A wait exceeded its timeout after the connection was open (or during the TLS handshake).
    class TimeoutError < Error; end

    # The answer is larger than {Request#max_body_bytes}.
    class BodyTooLarge < Error; end
  end
end
