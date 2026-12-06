# frozen_string_literal: true

require "socket"

# A tiny threaded HTTP/1.1 server on a TCP socket, for the default adapter's tests. Each request
# is parsed (request line, headers, a Content-Length body) and handed to the block, which writes
# the response to the socket itself (so it can stall, drop, stream or lie).
class TestServer
  Request = Struct.new(:line, :verb, :target, :headers, :body, :connection_id, keyword_init: true)

  attr_reader :port, :requests, :connections

  def initialize(&handler)
    @handler = handler
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @requests = []
    @connections = 0
    @mutex = Mutex.new
    @threads = []
    @sockets = []
    @acceptor = Thread.new { accept_loop }
  end

  def url(path = "/")
    "http://127.0.0.1:#{port}#{path}"
  end

  def stop
    @acceptor.kill
    @server.close unless @server.closed?
    @mutex.synchronize { @sockets.each { |s| s.close unless s.closed? } }
    @threads.each(&:kill)
  end

  def self.respond(io, status, body = "", headers = {})
    head = +"HTTP/1.1 #{status} X\r\n"
    all = {"Content-Length" => body.bytesize.to_s}.merge(headers)
    all.each { |name, value| head << "#{name}: #{value}\r\n" }
    io.write("#{head}\r\n#{body}")
  end

  private

  def accept_loop
    loop do
      socket = @server.accept
      id = @mutex.synchronize do
        @connections += 1
        @sockets << socket
        @connections
      end
      @threads << Thread.new { serve(socket, id) }
    end
  rescue IOError, SystemCallError
    nil
  end

  def serve(socket, id)
    loop do
      line = socket.gets("\r\n")
      break if line.nil?
      headers = {}
      while (header = socket.gets("\r\n")) && header != "\r\n"
        name, value = header.chomp.split(": ", 2)
        headers[name.downcase] = value
      end
      length = headers["content-length"].to_i
      body = length.positive? ? socket.read(length) : "".b
      verb, target, = line.split(" ")
      request = Request.new(line: line.chomp, verb: verb, target: target, headers: headers, body: body, connection_id: id)
      @mutex.synchronize { @requests << request }
      result = @handler.call(request, socket)
      break if result == :close
    end
  rescue IOError, SystemCallError
    nil
  ensure
    socket.close unless socket.closed?
  end
end
