# frozen_string_literal: true

require "test_helper"
require "proofage/adapters/faraday"

# Error mapping and request shaping of the Faraday adapter, with a stand-in connection. The
# wire behaviour (exact query bytes, streaming) is covered end to end in e2e_test.rb.
class FaradayAdapterTest < Minitest::Test
  Connection = Struct.new(:behaviour, :seen) do
    def run_request(verb, url, body, headers)
      seen << [verb, url, body, headers]
      req = Struct.new(:options, :params).new(
        Struct.new(:params_encoder, :open_timeout, :read_timeout, :write_timeout, :on_data).new, {}
      )
      yield req
      behaviour.call(req)
    end
  end

  def adapter_with(&behaviour)
    connection = Connection.new(behaviour, [])
    adapter = ProofAge::Adapters::Faraday.new
    adapter.define_singleton_method(:connection) { connection }
    [adapter, connection]
  end

  def request(url: "http://127.0.0.1:1/v1/x?a=1", verb: "GET", body: nil, headers: {})
    ProofAge::HTTP::Request.new(verb: verb, url: url, headers: headers, body: body, open_timeout: 3.0, read_timeout: 4.0,
      write_timeout: 5.0, max_body_bytes: 100)
  end

  def faraday_response(status, body = "", headers = {})
    Struct.new(:status, :headers, :body).new(status, headers, body)
  end

  def test_the_path_and_the_prebuilt_query_are_passed_through_untouched
    adapter, connection = adapter_with { |req| faraday_response(200, "ok", {"Content-Type" => "text/plain"}) }
    response = adapter.call(request(url: "http://h:1/v1/x?a=x%20y%2Bz&b=%C3%A9"))
    verb, url, = connection.seen.first
    assert_equal :get, verb
    assert_equal "http://h:1/v1/x", url
    assert_equal 200, response.status
    assert_equal "ok", response.body
    assert_equal({"content-type" => "text/plain"}, response.headers)
  end

  def test_the_encoder_returns_the_query_as_given
    encoder = ProofAge::Adapters::Faraday::QueryPassThrough
    key = ProofAge::Adapters::Faraday::OPAQUE_QUERY_KEY
    query = "a=x%20y%2Bz&b=%C3%A9"
    assert_equal query, encoder.encode(encoder.decode(query))
    assert_equal "", encoder.encode({})
    assert_equal({key => query}, encoder.decode(query))
  end

  def test_timeouts_encoder_and_body_less_post_header
    seen_request = nil
    adapter, connection = adapter_with do |req|
      seen_request = req
      faraday_response(200)
    end
    adapter.call(request(verb: "POST"))
    assert_equal ProofAge::Adapters::Faraday::QueryPassThrough, seen_request.options.params_encoder
    assert_equal [3.0, 4.0, 5.0], [seen_request.options.open_timeout, seen_request.options.read_timeout, seen_request.options.write_timeout]
    assert_equal "0", connection.seen.first.last["Content-Length"]
    adapter.call(request(verb: "POST", body: "{}".b))
    refute connection.seen.last.last.key?("Content-Length")
  end

  def test_never_sent_is_decided_from_the_wrapped_exception_not_the_faraday_class
    {
      Errno::ECONNREFUSED.new => ProofAge::HTTP::ConnectError, SocketError.new("getaddrinfo") => ProofAge::HTTP::ConnectError,
      Errno::EHOSTUNREACH.new => ProofAge::HTTP::ConnectError, Errno::ENETUNREACH.new => ProofAge::HTTP::ConnectError,
      Errno::ECONNRESET.new => ProofAge::HTTP::Error, Errno::EPIPE.new => ProofAge::HTTP::Error, EOFError.new => ProofAge::HTTP::Error,
      Net::OpenTimeout.new("Failed to open TCP connection to h:1 (execution expired)") => ProofAge::HTTP::ConnectError
    }.each do |wrapped, expected|
      adapter, = adapter_with { |_req| raise Faraday::ConnectionFailed, wrapped }
      error = assert_raises(ProofAge::HTTP::Error, wrapped.class.to_s) { adapter.call(request) }
      if expected == ProofAge::HTTP::ConnectError
        assert_kind_of ProofAge::HTTP::ConnectError, error, wrapped.class.to_s
      else
        refute_kind_of ProofAge::HTTP::ConnectError, error, wrapped.class.to_s
      end
    end
  end

  def test_a_handshake_timeout_over_https_is_a_timeout_not_a_connect_error
    adapter, = adapter_with { |_req| raise Faraday::ConnectionFailed, Net::OpenTimeout.new("Net::OpenTimeout") }
    error = assert_raises(ProofAge::HTTP::TimeoutError) { adapter.call(request(url: "https://h/v1/x")) }
    refute_kind_of ProofAge::HTTP::ConnectError, error
  end

  def test_timeouts_and_tls_failures
    adapter, = adapter_with { |_req| raise Faraday::TimeoutError, Net::ReadTimeout.new }
    assert_raises(ProofAge::HTTP::TimeoutError) { adapter.call(request) }
    adapter, = adapter_with { |_req| raise Faraday::SSLError, OpenSSL::SSL::SSLError.new("certificate verify failed") }
    error = assert_raises(ProofAge::HTTP::Error) { adapter.call(request) }
    refute_kind_of ProofAge::HTTP::ConnectError, error
    adapter, = adapter_with { |_req| raise Faraday::ClientError, "x" }
    assert_raises(ProofAge::HTTP::Error) { adapter.call(request) }
  end

  def test_an_oversized_body_is_refused_after_the_fact
    adapter, = adapter_with { |_req| faraday_response(200, "x" * 101) }
    assert_raises(ProofAge::HTTP::BodyTooLarge) { adapter.call(request) }
  end

  def test_an_adapter_without_streaming_support_hands_the_buffered_body_to_the_block
    adapter, = adapter_with { |_req| faraday_response(200, "whole body") }
    chunks = []
    response = adapter.call(request) { |chunk| chunks << chunk }
    assert_equal ["whole body"], chunks
    assert_nil response.body
  end

  def test_a_new_pid_builds_a_new_connection_without_closing_the_old_one
    adapter = ProofAge::Adapters::Faraday.new
    first = adapter.send(:connection)
    assert_same first, adapter.send(:connection)
    adapter.instance_variable_set(:@pid, Process.pid + 1)
    refute_same first, adapter.send(:connection)
  end

  def test_the_connection_has_no_middleware_but_the_adapter
    connection = ProofAge::Adapters::Faraday.new.send(:connection)
    assert_empty connection.builder.handlers
  end
end
