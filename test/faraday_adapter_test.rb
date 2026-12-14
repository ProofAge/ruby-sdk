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

  def test_the_middleware_app_is_built_with_the_connection_not_lazily_by_the_first_threads
    adapter = ProofAge::Adapters::Faraday.new
    connection = adapter.send(:connection)
    refute_nil connection.builder.instance_variable_get(:@app),
      "Faraday's app must exist before threads share the connection (RackBuilder#app is @app ||=)"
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

  def connect_message(detail = "Connection refused") = "Failed to open TCP connection to h:1 (#{detail})"

  def test_never_sent_is_decided_from_the_wrapped_exception_and_the_connect_phase_evidence
    {
      Errno::ECONNREFUSED.new.exception(connect_message) => true, SocketError.new.exception(connect_message("getaddrinfo")) => true,
      Errno::EHOSTUNREACH.new.exception(connect_message) => true, Errno::ENETUNREACH.new.exception(connect_message) => true,
      Net::OpenTimeout.new(connect_message("execution expired")) => true,
      # the same classes after the connection was open, and the rest of ConnectionFailed's catch-all
      Errno::EHOSTUNREACH.new.exception("write") => false, Errno::ENETUNREACH.new => false, Errno::ECONNREFUSED.new => false,
      Errno::ECONNRESET.new => false, Errno::EPIPE.new => false, EOFError.new => false
    }.each do |wrapped, never_sent|
      adapter, = adapter_with { |_req| raise Faraday::ConnectionFailed, wrapped }
      error = assert_raises(ProofAge::HTTP::Error, wrapped.class.to_s) { adapter.call(request) }
      assert_equal never_sent, error.is_a?(ProofAge::HTTP::ConnectError), "#{wrapped.class}: #{wrapped.message}"
    end
  end

  def test_the_connect_phase_evidence_is_also_read_from_a_timeout_error
    adapter, = adapter_with { |_req| raise Faraday::TimeoutError, Net::OpenTimeout.new(connect_message("execution expired")) }
    assert_raises(ProofAge::HTTP::ConnectError) { adapter.call(request) }
  end

  def test_a_handshake_timeout_over_https_is_a_timeout_not_a_connect_error
    adapter, = adapter_with { |_req| raise Faraday::ConnectionFailed, Net::OpenTimeout.new("Net::OpenTimeout") }
    error = assert_raises(ProofAge::HTTP::TimeoutError) { adapter.call(request(url: "https://h/v1/x")) }
    refute_kind_of ProofAge::HTTP::ConnectError, error
  end

  def test_real_faraday_maps_a_refused_port_and_an_unresolvable_host_to_connect_errors
    port = TCPServer.new("127.0.0.1", 0).then { |s| s.addr[1].tap { s.close } }
    adapter = ProofAge::Adapters::Faraday.new
    error = assert_raises(ProofAge::HTTP::ConnectError) { adapter.call(request(url: "http://127.0.0.1:#{port}/v1/x")) }
    assert_kind_of Errno::ECONNREFUSED, error.cause.wrapped_exception
    assert_raises(ProofAge::HTTP::ConnectError) { adapter.call(request(url: "http://proofage-no-such-host.invalid/v1/x")) }
  end

  def test_real_faraday_never_resends_a_request_on_a_dropped_keep_alive_connection
    require "support/test_server"
    [:net_http, :net_http_persistent].each do |name|
      require "faraday/net_http_persistent" if name == :net_http_persistent
      served = 0
      # The first request is answered and the connection kept; the server reads the second one and
      # drops the connection without answering: an HTTP library with its own retry sends it again.
      server = TestServer.new do |_r, io|
        served += 1
        (served == 1) ? TestServer.respond(io, 200, "first") : :close
      end
      adapter = ProofAge::Adapters::Faraday.new(adapter: name)
      url = "http://127.0.0.1:#{server.port}/v1/x"
      assert_equal "first", adapter.call(request(url: url)).body
      assert_raises(ProofAge::HTTP::Error, name.to_s) do
        adapter.call(request(url: url, verb: "DELETE", body: "{}".b, headers: {"Content-Type" => "application/json"}))
      end
      assert_equal 2, server.requests.size, "#{name}: the DELETE was sent once, never resent by the HTTP library"
    ensure
      server&.stop
    end
  end

  def test_a_block_that_raises_is_not_turned_into_a_transport_error
    adapter, = adapter_with { |req| req.options.on_data.call("chunk", 5, Struct.new(:status).new(200)) }
    [Errno::ENOSPC.new, IOError.new("full"), Timeout::Error.new("slow")].each do |failure|
      error = assert_raises(failure.class) { adapter.call(request) { |_chunk| raise failure } }
      assert_same failure, error
    end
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

  # A server that promises 100 bytes, sends 3 and closes the connection.
  def truncating_server
    require "socket"
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      socket = server.accept
      while (line = socket.gets) && line != "\r\n"; end
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: 100\r\n\r\nabc")
      socket.close
    end
    yield "http://127.0.0.1:#{server.addr[1]}"
  ensure
    thread&.join(5)
    server&.close
  end

  def test_a_body_cut_short_below_its_content_length_is_a_transport_error
    [:net_http, :net_http_persistent].each do |name|
      begin
        require "faraday/net_http_persistent" if name == :net_http_persistent
      rescue LoadError
        skip "faraday-net_http_persistent not installed"
      end
      truncating_server do |origin|
        adapter = ProofAge::Adapters::Faraday.new(adapter: name)
        error = assert_raises(ProofAge::HTTP::Error, name.to_s) { adapter.call(request(url: "#{origin}/v1/x")) }
        refute_nil error.cause, name.to_s
      end
      truncating_server do |origin|
        c = ProofAge::Client.new(api_key: "pk", secret_key: "sk", base_url: origin, retry_attempts: 1,
          adapter: ProofAge::Adapters::Faraday.new(adapter: name))
        assert_raises(ProofAge::TransportError, name.to_s) { c.verifications.download_media("v1", "m1") { |_chunk| nil } }
      end
    end
  end
end
