# frozen_string_literal: true

require "json"
require "socket"
require "uri"

# A stand-in for Heaven on a loopback port. It records each request and
# answers with the block, or in order from +script+. A reply is [status, body],
# [status, body, :close] to close the connection after the answer, or :drop to
# close it without an answer. Connections stay open between requests.
class FakeHeaven
  Seen = Struct.new(:method, :path, :query, :headers, :body, :at, :connection) do
    def json = body.empty? ? nil : JSON.parse(body)
    def key = headers["idempotency-key"]
    def line = "#{method} #{path}#{"?#{URI.encode_www_form(query)}" unless query.empty?}"
  end

  # How many connections were made to it.
  attr_reader :seen, :connections
  # Called with each request before it arrives, so that it can come late.
  attr_writer :network

  def initialize(*script, &answer)
    @answer = answer || ->(_) { script.shift || self.class.refusal(500, "not_scripted") }
    @seen = []
    @open = []
    @connections = 0
    @lock = Mutex.new
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new do
      loop { Thread.new(@server.accept) { handle(_1) } }
    rescue IOError, Errno::EBADF
      nil
    end
  end

  def self.refusal(status, code, **more)
    [status, { error: { code: code, message: "Refused with #{code}.", **more } }]
  end

  # A sandbox with every field that Heaven always sends, and so for a job.
  def self.sandbox(state, **more)
    [200, { sandbox: "s", name: "web", state: state, reason: nil, run: "r", labels: {}, created_at: "2026-12-21T17:20:04Z",
            size: "small", nested: false, template: nil, template_digest: nil, idle_timeout_seconds: 0, idle_pause_at: nil,
            queued_at: nil, queue_expires_at: nil, started_at: nil, stopped_at: nil, stop_at: nil, cost: nil, **more }]
  end

  def self.job(state, **more)
    [200, { sandbox: "s", job: "j", state: state, reason: nil, exit_code: state == "finished" ? 0 : nil, stdout: "",
            stderr: "", encoding: "utf-8", truncated: false, stdout_bytes: 0, stderr_bytes: 0, next: "0.0",
            started_at: "2026-12-21T17:20:05Z", finished_at: nil, **more }]
  end

  def url = "http://127.0.0.1:#{@server.addr[1]}"

  def lines = seen.map(&:line)

  # Close every open connection without a word, as a router does with idle
  # ones.
  def hang_up
    @lock.synchronize { @open.dup }.each do |sock|
      sock.close
    rescue IOError
      nil
    end
  end

  def close
    @server.close
    @thread.kill
    hang_up
  end

  private

  def handle(sock)
    number = @lock.synchronize do
      @open << sock
      @connections += 1
    end
    while (request = sock.gets)
      method, target, = request.split(" ", 3)
      headers = {}
      while (h = sock.gets) && h != "\r\n"
        k, v = h.split(":", 2)
        headers[k.downcase] = v.strip
      end
      body = sock.read(headers["content-length"].to_i)
      uri = URI.parse(target)
      now = defined?(Heaven::Clock) ? Heaven::Clock.now : 0
      seen = Seen.new(method, uri.path, URI.decode_www_form(uri.query || "").to_h, headers, body.b, now, number)
      @network&.call(seen)
      @lock.synchronize { @seen << seen }
      status, payload, after = @answer.call(seen)
      break if status == :drop

      raw = payload.is_a?(String) ? payload.b : JSON.generate(payload).b
      closing = after == :close ? "Connection: close\r\n" : ""
      sock.write("HTTP/1.1 #{status} X\r\nContent-Length: #{raw.bytesize}\r\n#{closing}\r\n", raw)
      break if after == :close
    end
  rescue IOError, SystemCallError
    nil
  ensure
    @lock.synchronize { @open.delete(sock) }
    begin
      sock.close
    rescue IOError
      nil
    end
  end
end
