# frozen_string_literal: true

require "test_helper"
require "support/test_server"
require "timeout"

class NetHttpAdapterTest < Minitest::Test
  def setup
    @servers = []
    @adapters = []
  end

  def teardown
    @servers.each(&:stop)
    @adapters.each(&:close)
    super
  end

  def server(&handler)
    handler ||= ->(_request, io) { TestServer.respond(io, 200, "ok") }
    TestServer.new(&handler).tap { |s| @servers << s }
  end

  def adapter(klass = ProofAge::HTTP::NetHTTPAdapter)
    klass.new.tap { |a| @adapters << a }
  end

  def req(url, verb: "GET", body: nil, headers: {}, read_timeout: 5.0, max: 1024 * 1024)
    ProofAge::HTTP::Request.new(verb: verb, url: url, headers: headers, body: body, open_timeout: 5.0, read_timeout: read_timeout,
      write_timeout: 5.0, max_body_bytes: max)
  end

  # --- request bytes ---------------------------------------------------------------------

  def test_the_request_target_is_sent_byte_for_byte
    s = server
    target = "/p/v1/verifications/a%2Fb?cursor=abc%20def&status=approved%2Cdeclined&z=%C3%A9"
    adapter.call(req(s.url(target)))
    assert_equal "GET #{target} HTTP/1.1", s.requests.first.line
  end

  def test_headers_body_and_content_length_of_a_post_with_a_body
    s = server
    adapter.call(req(s.url("/x"), verb: "POST", body: '{"a":"é"}'.b, headers: {"Content-Type" => "application/json", "X-Timestamp" => "1", "User-Agent" => "UA/1"}))
    request = s.requests.first
    assert_equal '{"a":"é"}'.b, request.body.b
    assert_equal "10", request.headers["content-length"]
    assert_equal "application/json", request.headers["content-type"]
    assert_equal "UA/1", request.headers["user-agent"]
    assert_equal "1", request.headers["x-timestamp"]
  end

  def test_a_body_less_post_sends_content_length_zero_and_no_content_type_or_warning
    s = server
    adapter.call(req(s.url("/submit"), verb: "POST"))
    request = s.requests.first
    assert_equal "0", request.headers["content-length"]
    refute request.headers.key?("content-type")
    assert_equal "", request.body.to_s
  end

  def test_a_get_sends_no_content_length_and_a_delete_with_a_body_sends_it
    s = server
    adapter.call(req(s.url("/g")))
    refute s.requests.last.headers.key?("content-length")
    adapter.call(req(s.url("/d"), verb: "DELETE", body: '{"reason_code":"other"}', headers: {"Content-Type" => "application/json"}))
    assert_equal '{"reason_code":"other"}', s.requests.last.body
    assert_equal "DELETE /d HTTP/1.1", s.requests.last.line
  end

  def test_the_response_has_lower_case_headers_and_a_binary_body_and_redirects_are_not_followed
    s = server { |_r, io| TestServer.respond(io, 302, "moved", "Location" => "http://elsewhere.invalid/", "X-Multi" => "a", "Content-Type" => "text/plain") }
    response = adapter.call(req(s.url("/r")))
    assert_equal 302, response.status
    assert_equal "http://elsewhere.invalid/", response.headers["location"]
    assert_equal "text/plain", response.headers["content-type"]
    assert_equal "moved", response.body
    assert_equal Encoding::BINARY, response.body.encoding
    assert_equal 1, s.requests.size
  end

  # --- pool ------------------------------------------------------------------------------

  def test_sequential_requests_reuse_one_connection
    s = server
    a = adapter
    3.times { a.call(req(s.url("/x"))) }
    assert_equal 1, s.connections
  end

  def test_concurrent_requests_never_share_a_connection
    gate = Queue.new
    s = server do |_r, io|
      gate.pop
      TestServer.respond(io, 200, "ok")
    end
    a = adapter
    threads = Array.new(4) { Thread.new { a.call(req(s.url("/x"))).status } }
    sleep 0.1 until s.requests.size == 4
    4.times { gate << true }
    assert_equal [200] * 4, threads.map(&:value)
    assert_equal 4, s.connections
  end

  def test_at_most_eight_connections_are_kept_idle
    s = server
    a = adapter
    gate = Queue.new
    waiting = server do |_r, io|
      gate.pop
      TestServer.respond(io, 200, "ok")
    end
    threads = Array.new(10) { Thread.new { a.call(req(waiting.url("/x"))) } }
    sleep 0.05 until waiting.requests.size == 10
    10.times { gate << true }
    threads.each(&:join)
    idle = a.instance_variable_get(:@idle)
    assert_equal 8, idle.size
    refute_nil s
  end

  def test_connection_close_is_honoured
    s = server { |_r, io| TestServer.respond(io, 200, "ok", "Connection" => "close") && :close }
    a = adapter
    2.times { assert_equal "ok", a.call(req(s.url("/x"))).body }
    assert_equal 2, s.connections
  end

  def test_an_idle_connection_older_than_the_keep_alive_timeout_is_dropped_on_checkout
    clock = [0.0]
    klass = Class.new(ProofAge::HTTP::NetHTTPAdapter) { define_method(:monotonic) { clock[0] } }
    s = server
    a = adapter(klass)
    a.call(req(s.url("/x")))
    clock[0] += 1.0
    a.call(req(s.url("/x")))
    assert_equal 1, s.connections, "within the keep-alive timeout"
    clock[0] += 10.0
    a.call(req(s.url("/x")))
    assert_equal 2, s.connections, "past the keep-alive timeout"
  end

  # --- no hidden resend ------------------------------------------------------------------

  def test_net_http_never_resends_a_request_on_a_dropped_keep_alive_connection
    # The server reads the second request and drops the connection without answering: by
    # default Net::HTTP would send an idempotent-looking request (a DELETE) again.
    served = 0
    s = server do |_r, io|
      served += 1
      if served == 1
        TestServer.respond(io, 200, "first")
      else
        :close
      end
    end
    a = adapter
    assert_equal "first", a.call(req(s.url("/x"))).body
    assert_raises(ProofAge::HTTP::Error) { a.call(req(s.url("/x"), verb: "DELETE", body: "{}")) }
    assert_equal 2, s.requests.size, "the DELETE was seen once, never resent"
    assert_equal 1, s.connections, "no silent reconnect"
  end

  # --- check-in is decided in ensure -----------------------------------------------------

  def streaming_server
    server do |request, io|
      if request.target == "/stream"
        io.write("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\nContent-Type: image/jpeg\r\n\r\n")
        io.write("x" * 1000)
        sleep 5
        :close
      else
        TestServer.respond(io, 200, "answer-for-#{request.target}")
      end
    end
  end

  def assert_next_request_gets_its_own_answer(a, s, label)
    response = a.call(req(s.url("/next")))
    assert_equal "answer-for-/next", response.body, label
    assert_equal 2, s.connections, "#{label}: the half-read connection was closed, not reused"
  end

  def test_break_out_of_a_download_block_closes_the_connection
    s = streaming_server
    a = adapter
    a.call(req(s.url("/stream"))) { |_chunk| break }
    assert_next_request_gets_its_own_answer(a, s, "break")
  end

  def test_throw_out_of_a_download_block_closes_the_connection
    s = streaming_server
    a = adapter
    catch(:stop) { a.call(req(s.url("/stream"))) { |_chunk| throw :stop } }
    assert_next_request_gets_its_own_answer(a, s, "throw")
  end

  def test_an_exception_in_a_download_block_closes_the_connection
    s = streaming_server
    a = adapter
    assert_raises(RuntimeError) { a.call(req(s.url("/stream"))) { |_chunk| raise "stop" } }
    assert_next_request_gets_its_own_answer(a, s, "raise")
  end

  def test_thread_raise_during_a_download_closes_the_connection
    s = streaming_server
    a = adapter
    first_chunk = Queue.new
    thread = Thread.new do
      a.call(req(s.url("/stream"))) { |_chunk| first_chunk << true }
    rescue => e
      e
    end
    first_chunk.pop
    thread.raise(Class.new(StandardError), "killed")
    thread.join
    assert_next_request_gets_its_own_answer(a, s, "Thread#raise")
  end

  def test_timeout_timeout_around_a_stalled_call_closes_the_connection
    s = server do |request, io|
      if request.target == "/stall"
        sleep 5
        :close
      else
        TestServer.respond(io, 200, "answer-for-#{request.target}")
      end
    end
    a = adapter
    assert_raises(Timeout::Error) { Timeout.timeout(0.3) { a.call(req(s.url("/stall"))) } }
    assert_next_request_gets_its_own_answer(a, s, "Timeout.timeout")
  end

  def test_a_complete_streamed_body_returns_the_connection_to_the_pool
    s = server { |_r, io| TestServer.respond(io, 200, "x" * 5000) }
    a = adapter
    chunks = []
    response = a.call(req(s.url("/x"))) { |chunk| chunks << chunk }
    assert_nil response.body
    assert_equal "x" * 5000, chunks.join
    a.call(req(s.url("/x")))
    assert_equal 1, s.connections
  end

  def test_an_error_answer_is_buffered_even_with_a_block
    s = server { |_r, io| TestServer.respond(io, 404, '{"error":{"code":"MEDIA_NOT_FOUND"}}') }
    chunks = []
    response = adapter.call(req(s.url("/x"))) { |chunk| chunks << chunk }
    assert_equal 404, response.status
    assert_empty chunks
    assert_equal '{"error":{"code":"MEDIA_NOT_FOUND"}}', response.body
  end

  def test_an_exception_from_the_block_comes_out_unchanged_and_closes_the_connection
    s = streaming_server
    a = adapter
    [Errno::ENOSPC.new("disk full"), IOError.new("closed stream"), Timeout::Error.new("block timeout"), SocketError.new("x"),
      Errno::ECONNREFUSED.new, RuntimeError.new("rt")].each do |failure|
      error = assert_raises(failure.class, failure.class.to_s) { a.call(req(s.url("/stream"))) { |_chunk| raise failure } }
      assert_same failure, error, "the original exception object, not a transport error"
      refute_kind_of ProofAge::HTTP::Error, error
    end
    assert_next_request_gets_its_own_answer_after(a, s, 6)
  end

  def assert_next_request_gets_its_own_answer_after(a, s, broken)
    assert_equal "answer-for-/next", a.call(req(s.url("/next"))).body
    assert_equal broken + 1, s.connections, "every half-read connection was closed, none reused"
  end

  def test_a_head_request_does_not_wait_for_a_body
    s = server { |request, io| io.write("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n") && ((request.verb == "HEAD") ? nil : io.write("hello")) }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    response = adapter.call(req(s.url("/x"), verb: "HEAD", read_timeout: 3.0))
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.5
    assert_equal 200, response.status
    assert_equal "5", response.headers["content-length"]
  end

  # --- caps ------------------------------------------------------------------------------

  def test_a_body_over_the_cap_raises_and_closes_the_connection
    s = server { |_r, io| TestServer.respond(io, 200, "x" * 5000) }
    a = adapter
    assert_raises(ProofAge::HTTP::BodyTooLarge) { a.call(req(s.url("/x"), max: 1000)) }
    assert_equal "x" * 5000, a.call(req(s.url("/x"))).body
    assert_equal 2, s.connections
  end

  # --- errors ----------------------------------------------------------------------------

  def closed_port
    probe = TCPServer.new("127.0.0.1", 0)
    probe.addr[1].tap { probe.close }
  end

  def test_connection_refused_is_a_connect_error
    error = assert_raises(ProofAge::HTTP::ConnectError) { adapter.call(req("http://127.0.0.1:#{closed_port}/x")) }
    assert_kind_of Errno::ECONNREFUSED, error.cause
  end

  def test_a_dns_failure_is_a_connect_error
    error = assert_raises(ProofAge::HTTP::ConnectError) { adapter.call(req("http://does-not-exist.invalid/x")) }
    assert_kind_of SocketError, error.cause
  end

  def test_a_read_timeout_is_a_timeout_error_not_a_connect_error
    s = server do |_r, _io|
      sleep 3
      :close
    end
    error = assert_raises(ProofAge::HTTP::TimeoutError) { adapter.call(req(s.url("/x"), read_timeout: 0.3)) }
    assert_kind_of Net::ReadTimeout, error.cause
    refute_kind_of ProofAge::HTTP::ConnectError, error
  end

  def test_a_tls_failure_is_never_a_connect_error
    s = server do |_r, io|
      io.write("this is not tls")
      :close
    end
    error = assert_raises(ProofAge::HTTP::Error) { adapter.call(req("https://127.0.0.1:#{s.port}/x")) }
    refute_kind_of ProofAge::HTTP::ConnectError, error
  end

  def test_a_stalled_tls_handshake_is_a_timeout_never_a_connect_error
    s = server do |_r, _io|
      sleep 3
      :close
    end
    # The TCP connect succeeds, the server never speaks TLS: Net::HTTP raises Net::OpenTimeout
    # from the handshake, which a server may have seen.
    request = req("https://127.0.0.1:#{s.port}/x")
    request.open_timeout = 0.4
    error = assert_raises(ProofAge::HTTP::TimeoutError) { adapter.call(request) }
    refute_kind_of ProofAge::HTTP::ConnectError, error
  end

  def connect_message(detail = "Connection refused") = "Failed to open TCP connection to 10.0.0.1:443 (#{detail})"

  def test_never_sent_needs_the_connect_phase_evidence_for_every_class
    # The same classes raised after the connection was open (a read or write) are not "never sent".
    [Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EADDRNOTAVAIL, SocketError].each do |klass|
      assert ProofAge::HTTP.never_sent?(klass.new.exception(connect_message)), "#{klass} from the connect"
      refute ProofAge::HTTP.never_sent?(klass.new.exception("read failed")), "#{klass} later"
      refute ProofAge::HTTP.never_sent?(klass.new), "#{klass} with no message"
    end
    refute ProofAge::HTTP.never_sent?(Errno::ECONNRESET.new.exception(connect_message))
    refute ProofAge::HTTP.never_sent?(EOFError.new)
    refute ProofAge::HTTP.never_sent?(Net::ReadTimeout.new)
    refute ProofAge::HTTP.never_sent?(OpenSSL::SSL::SSLError.new(connect_message))
    # The messages Net::HTTP really raises for a TCP connect that times out, per Ruby version.
    ["Failed to open TCP connection to 10.0.0.1:443 (execution expired)",
      "Failed to open TCP connection to 10.0.0.1:443 (user specified timeout for 10.0.0.1:443)",
      "Failed to open TCP connection to 10.0.0.1:443 (user specified timeout for 10.0.0.1 port 443)"].each do |message|
      assert ProofAge::HTTP.never_sent?(Net::OpenTimeout.new(message)), message
    end
    refute ProofAge::HTTP.never_sent?(Net::OpenTimeout.new("anything")), "no evidence, even over http"
    refute ProofAge::HTTP.never_sent?(Net::OpenTimeout.new("Net::OpenTimeout")), "a TLS handshake timeout"
    refute ProofAge::HTTP.never_sent?(Net::OpenTimeout.new("SSL/TLS handshake timed out"))
  end

  # --- proxy -----------------------------------------------------------------------------

  def test_the_proxy_comes_from_http_proxy_and_no_proxy_is_honoured
    # Ruby never proxies a loopback host, so the target is a documentation address (TEST-NET-3).
    proxy = server { |_r, io| TestServer.respond(io, 200, "via-proxy") }
    with_env("http_proxy" => "http://127.0.0.1:#{proxy.port}", "HTTP_PROXY" => nil, "no_proxy" => nil, "NO_PROXY" => nil, "REQUEST_METHOD" => nil) do
      response = adapter.call(req("http://203.0.113.9/v1/x?a=1"))
      assert_equal "via-proxy", response.body
      assert_equal "GET http://203.0.113.9/v1/x?a=1 HTTP/1.1", proxy.requests.first.line
    end
    refused = server { |_r, io| TestServer.respond(io, 200, "should not be reached") }
    with_env("http_proxy" => "http://127.0.0.1:#{refused.port}", "no_proxy" => "203.0.113.9", "NO_PROXY" => nil, "HTTP_PROXY" => nil, "REQUEST_METHOD" => nil) do
      assert_raises(ProofAge::HTTP::Error) { adapter.call(req("http://203.0.113.9/v1/x", read_timeout: 1.0).tap { |r| r.open_timeout = 0.3 }) }
      assert_empty refused.requests, "no_proxy keeps the request off the proxy"
    end
  end

  def test_proxy_credentials_are_percent_decoded
    proxy = server { |_r, io| TestServer.respond(io, 200, "via-proxy") }
    with_env("http_proxy" => "http://us%40er:p%40ss%3Aword@127.0.0.1:#{proxy.port}", "HTTP_PROXY" => nil, "no_proxy" => nil, "NO_PROXY" => nil, "REQUEST_METHOD" => nil) do
      assert_equal "via-proxy", adapter.call(req("http://203.0.113.9/v1/x")).body
    end
    assert_equal "Basic #{["us@er:p@ss:word"].pack("m0")}", proxy.requests.first.headers["proxy-authorization"]
    assert_nil ProofAge::HTTP::NetHTTPAdapter.new.send(:decode_userinfo, nil)
  end

  # --- fork guard ------------------------------------------------------------------------

  # Spies on Net::HTTP#finish: a child must never call it on a connection it inherited, because on
  # an SSL socket it would send a TLS close_notify on the socket the parent still uses.
  module FinishSpy
    def finish
      (Thread.main[:finished] ||= []) << object_id
      super
    end
  end

  def test_a_forked_child_never_uses_or_finishes_the_parents_pooled_connection
    skip "fork is not available" unless Process.respond_to?(:fork) && RUBY_ENGINE != "jruby"
    s = server { |request, io| TestServer.respond(io, 200, "pid-#{request.headers["x-marker"]}") }
    a = adapter
    assert_equal "pid-parent", a.call(req(s.url("/x"), headers: {"X-Marker" => "parent"})).body
    assert_equal 1, s.connections
    inherited = a.instance_variable_get(:@idle).map { |c| c.http.object_id }
    refute_empty inherited

    reader, writer = IO.pipe
    pid = fork do
      reader.close
      Net::HTTP.prepend(FinishSpy)
      answer = a.call(req(s.url("/x"), headers: {"X-Marker" => "child"})).body
      a.close # the child's own connection is finished, the inherited one is only dropped
      writer.write(JSON.generate(answer: answer, finished: Thread.main[:finished] || [], inherited: inherited))
      writer.close
      exit!(0)
    end
    writer.close
    child = JSON.parse(reader.read)
    Process.wait(pid)
    assert_equal "pid-child", child["answer"]
    assert_empty child["finished"] & child["inherited"], "finish was called on a connection inherited from the parent"
    refute_empty child["finished"], "the spy works: the child's own connection was finished by close"
    assert_equal 2, s.connections, "the child opened its own connection"
    assert_equal "pid-parent", a.call(req(s.url("/x"), headers: {"X-Marker" => "parent"})).body
    assert_equal 2, s.connections, "the parent's pooled connection survived the child"
  end

  # The first thing a child does is close, or discard an inherited connection: neither may finish it.
  def test_close_and_discard_in_a_child_never_finish_an_inherited_connection
    skip "fork is not available" unless Process.respond_to?(:fork) && RUBY_ENGINE != "jruby"
    s = server
    {"close" => ->(a, _conn) { a.close }, "discard" => ->(a, conn) { a.send(:discard, conn) }}.each do |label, first_action|
      a = adapter
      a.call(req(s.url("/x")))
      conn = a.instance_variable_get(:@idle).first
      inherited = [conn.http.object_id]
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        Net::HTTP.prepend(FinishSpy)
        first_action.call(a, conn)
        writer.write(JSON.generate(finished: Thread.main[:finished] || [], started: conn.http.started?))
        writer.close
        exit!(0)
      end
      writer.close
      child = JSON.parse(reader.read)
      Process.wait(pid)
      assert_empty child["finished"] & inherited, "#{label} as the child's first action finished an inherited connection"
      assert child["started"], "#{label}: the inherited connection was left open"
      assert_equal "ok", a.call(req(s.url("/x"))).body, "#{label}: the parent's connection still works"
    end
  end
end
