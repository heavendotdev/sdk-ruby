# frozen_string_literal: true

require "json"
require "socket"
require "stringio"
require "uri"
require "zlib"

# A stand-in for Heaven's lobby on a loopback port, for tests and the
# example. It records each request and answers from a script, one reply
# per request in order, then from +default+ (a proc of the request).
#
# A reply is [status, body] or [status, body, headers]. +body+ is a JSON
# value, a String sent as it is, DROP (close without answering, as a lost
# answer looks to the client), [CUT, value] (headers, then half the
# body) or [:sleep, seconds, reply] to answer late.
class FakeHeaven
  DROP = :drop
  CUT = :cut

  Seen = Struct.new(:method, :path, :query, :headers, :body) do
    def json = body.empty? ? nil : JSON.parse(body)
  end

  attr_reader :seen, :script
  attr_accessor :default

  def initialize(script = [], default: nil)
    @script = script.dup
    @default = default
    @seen = []
    @lock = Mutex.new
    @server = TCPServer.new("127.0.0.1", 0)
    @threads = []
    @thread = Thread.new { serve }
  end

  def self.open(script = [], **kw)
    fake = new(script, **kw)
    yield fake
  ensure
    fake&.close
  end

  def url = "http://127.0.0.1:#{@server.addr[1]}"

  def close
    @server.close
    @thread.kill
    @threads.each(&:kill)
  end

  def self.ok(data, headers = {}) = [200, { "version" => 1, "data" => data }, headers]

  def self.refusal(status, headers = {}, **error)
    headers = headers.merge("Retry-After" => error[:retry_after].to_s) if error.key?(:retry_after)
    [status, { "version" => 1, "error" => error.transform_keys(&:to_s) }, headers]
  end

  private

  def serve
    loop do
      sock = @server.accept
      @threads << Thread.new(sock) { handle(_1) }
    end
  rescue IOError, Errno::EBADF
    nil
  end

  def handle(sock)
    line = sock.gets or return
    method, target, = line.split(" ", 3)
    headers = {}
    while (h = sock.gets) && h != "\r\n"
      k, v = h.split(":", 2)
      headers[k.strip.downcase] = v.strip
    end
    body = sock.read(headers["content-length"].to_i) || ""
    uri = URI.parse(target)
    query = {}
    URI.decode_www_form(uri.query || "").each { |k, v| (query[k] ||= []) << v }
    seen = Seen.new(method, uri.path, query, headers, body.b)
    reply = @lock.synchronize do
      @seen << seen
      @script.empty? ? (@default ? @default.call(seen) : [500, "no reply scripted"]) : @script.shift
    end
    write(sock, seen, *reply)
  rescue IOError, SystemCallError
    nil
  ensure
    sock.close unless sock.closed?
  end

  def write(sock, seen, status, payload, headers = {})
    if payload.is_a?(Array) && payload.first == :sleep
      sleep payload[1]
      return write(sock, seen, *payload[2])
    end
    return if payload == DROP

    cut = payload.is_a?(Array) && payload.first == CUT
    payload = payload[1] if cut
    raw = payload.is_a?(String) ? payload.b : JSON.generate(payload).b
    headers = { "Content-Type" => "application/json", "Heaven-Request-Id" => "req-from-fake" }.merge(headers)
    if seen.headers["accept-encoding"].to_s.include?("gzip") && raw.bytesize > 1024
      io = StringIO.new("".b)
      gz = Zlib::GzipWriter.new(io)
      gz.write(raw)
      gz.close
      raw = io.string
      headers["Content-Encoding"] = "gzip"
    end
    out = +"HTTP/1.1 #{status} X\r\n"
    headers.each { |k, v| out << "#{k}: #{v}\r\n" }
    out << "Content-Length: #{raw.bytesize}\r\nConnection: close\r\n\r\n"
    sock.write(out)
    sock.write(cut ? raw[0, raw.bytesize / 2] : raw)
  end
end
