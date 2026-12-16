# frozen_string_literal: true

require "socket"
require "io/wait"
require "rack/utils"

module ReviewNotes
  # A tiny HTTP/1.1 server for the gate and the tests, on 127.0.0.1 only. One
  # thread per connection, one request per connection. Not for production.
  #
  # The app reads the body itself, through rack.input, so a guard that refuses
  # a request answers before the body is read (W5), and a body over its limit
  # is never read in full (C2).
  class Server
    HOST = "127.0.0.1"
    MAX_HEAD = 16 * 1024

    def initialize(app, port: 0, host: HOST)
      raise ArgumentError, "the bundled server binds #{HOST} only" unless host == HOST

      @app = app
      @listener = TCPServer.new(HOST, port)
    end

    def address = @listener.local_address
    def port = address.ip_port

    def start
      @thread = Thread.new do
        loop do
          client = @listener.accept
          Thread.new(client) { |socket| serve(socket) }
        rescue IOError, Errno::EBADF
          break # stopped
        end
      end
      self
    end

    def stop
      @listener.close
      @thread&.join
    end

    private

    def serve(socket)
      env = read_head(socket)
      status, headers, body = env ? @app.call(env) : [400, { "content-type" => "text/plain" }, ["bad request\n"]]
      write_response(socket, status, headers, body)
      linger(socket)
    rescue StandardError
      nil # the client went away
    ensure
      socket.close unless socket.closed?
    end

    def read_head(socket)
      request_line = socket.gets("\r\n", MAX_HEAD)
      method, target, version = request_line.to_s.split(" ", 3)
      return nil unless method && target&.start_with?("/") && version.to_s.start_with?("HTTP/1.")

      headers = {}
      while (line = socket.gets("\r\n", MAX_HEAD)) && line != "\r\n"
        name, value = line.chomp("\r\n").split(":", 2)
        return nil unless value

        headers[name.strip.downcase] = value.strip
      end
      env_for(socket, method, target, headers)
    end

    def env_for(socket, method, target, headers)
      path, query = target.split("?", 2)
      length = headers["content-length"].to_s.match?(/\A\d+\z/) ? headers["content-length"].to_i : 0
      env = {
        "REQUEST_METHOD" => method, "SCRIPT_NAME" => "", "PATH_INFO" => path, "QUERY_STRING" => query.to_s,
        "SERVER_NAME" => HOST, "SERVER_PORT" => port.to_s, "SERVER_PROTOCOL" => "HTTP/1.1",
        "rack.url_scheme" => "http", "rack.input" => Body.new(socket, length), "rack.errors" => $stderr
      }
      env["CONTENT_TYPE"] = headers.delete("content-type") if headers.key?("content-type")
      env["CONTENT_LENGTH"] = headers.delete("content-length") if headers.key?("content-length")
      headers.each { |name, value| env["HTTP_#{name.upcase.tr("-", "_")}"] = value }
      env
    end

    def write_response(socket, status, headers, body)
      payload = +""
      body.each { |part| payload << part }
      body.close if body.respond_to?(:close)
      head = ["HTTP/1.1 #{status} #{Rack::Utils::HTTP_STATUS_CODES.fetch(status, "Status")}"]
      headers.each { |name, value| Array(value).each { |each| head << "#{name}: #{each}" } }
      head << "content-length: #{payload.bytesize}" unless status == 204 || status == 304
      head << "connection: close"
      socket.write("#{head.join("\r\n")}\r\n\r\n", status == 204 ? "" : payload)
    end

    # The client may still be sending a body nobody read; stop writing, then let
    # it finish, so closing doesn't reset the answer before it is read.
    def linger(socket)
      socket.close_write
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        break unless socket.wait_readable(0.5)
        break if socket.read_nonblock(64 * 1024, exception: false).nil?
      end
    end

    # rack.input: at most Content-Length bytes, read from the socket on demand.
    class Body
      def initialize(socket, length)
        @socket = socket
        @left = length
      end

      def read(length = nil, buffer = nil)
        wanted = length ? [length, @left].min : @left
        return (length.nil? || length.zero? ? +"" : nil) if wanted.zero?

        data = @socket.read(wanted).to_s
        @left = data.empty? ? 0 : @left - data.bytesize # a client that stops early has sent all it will
        buffer ? buffer.replace(data) : data
      end

      def gets = read(nil)

      def each
        while (chunk = read(16 * 1024))
          yield chunk
        end
      end

      def close = nil
    end
  end
end
