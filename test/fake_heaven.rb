# frozen_string_literal: true

require "json"
require "socket"
require "uri"

# A stand-in for Heaven on a loopback port. It records each request and
# answers with the block, or in order from +script+. A reply is [status, body],
# or :drop to close the connection without an answer.
class FakeHeaven
  Seen = Struct.new(:method, :path, :query, :headers, :body, :at) do
    def json = body.empty? ? nil : JSON.parse(body)
    def key = headers["idempotency-key"]
    def line = "#{method} #{path}#{"?#{URI.encode_www_form(query)}" unless query.empty?}"
  end

  attr_reader :seen

  def initialize(*script, &answer)
    @answer = answer || ->(_) { script.shift || self.class.refusal(500, "not_scripted") }
    @seen = []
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

  def self.sandbox(state, **more)
    [200, { sandbox: "s", name: "web", state: state, reason: nil, run: "r", labels: {}, created_at: "2026-12-21T17:20:04Z", **more }]
  end

  def self.job(state, **more)
    [200, { sandbox: "s", job: "j", state: state, reason: nil, exit_code: state == "finished" ? 0 : nil, stdout: "",
            stderr: "", encoding: "utf-8", truncated: false, next: "0.0", **more }]
  end

  def url = "http://127.0.0.1:#{@server.addr[1]}"

  def lines = seen.map(&:line)

  def close
    @server.close
    @thread.kill
  end

  private

  def handle(sock)
    method, target, = sock.gets.split(" ", 3)
    headers = {}
    while (h = sock.gets) && h != "\r\n"
      k, v = h.split(":", 2)
      headers[k.downcase] = v.strip
    end
    body = sock.read(headers["content-length"].to_i)
    uri = URI.parse(target)
    now = defined?(Heaven::Clock) ? Heaven::Clock.now : 0
    seen = Seen.new(method, uri.path, URI.decode_www_form(uri.query || "").to_h, headers, body.b, now)
    @lock.synchronize { @seen << seen }
    status, payload = @answer.call(seen)
    return if status == :drop

    raw = payload.is_a?(String) ? payload.b : JSON.generate(payload).b
    sock.write("HTTP/1.1 #{status} X\r\nContent-Length: #{raw.bytesize}\r\nConnection: close\r\n\r\n", raw)
  rescue IOError, SystemCallError
    nil
  ensure
    sock.close
  end
end
