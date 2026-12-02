# frozen_string_literal: true

require_relative "test_helper"
require "stringio"

# exec_stream against a loopback lobby that writes its answer a line at a
# time, chunked, as the lobby does.
class StreamLobby
  Seen = Struct.new(:target, :headers, :body)

  # The handler's side of one answer.
  class Reply
    def initialize(sock) = @sock = sock

    def begin_stream
      @sock.write("HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nHeaven-Request-Id: req-stream\r\n" \
                  "Transfer-Encoding: chunked\r\n\r\n")
      self
    end

    def raw(text)
      @sock.write("#{text.bytesize.to_s(16)}\r\n#{text}\r\n")
      self
    end

    def line(value) = raw("#{JSON.generate(value)}\n")
    def out(stream, data) = line(stream => [data].pack("m0"))
    def finish = @sock.write("0\r\n\r\n")
    def cut = @sock.close

    def refuse(status, body, type)
      @sock.write("HTTP/1.1 #{status} X\r\nContent-Type: #{type}\r\nContent-Length: #{body.bytesize}\r\n" \
                  "Connection: close\r\n\r\n#{body}")
    end
  end

  attr_reader :seen

  def initialize(&serve)
    @serve = serve
    @seen = []
    @server = TCPServer.new("127.0.0.1", 0)
    @threads = []
    @thread = Thread.new do
      loop { @threads << Thread.new(@server.accept) { |s| handle(s) } }
    rescue IOError, Errno::EBADF
      nil
    end
  end

  def url = "http://127.0.0.1:#{@server.addr[1]}"

  def close
    @server.close
    @thread.kill
    @threads.each(&:kill)
  end

  private

  def handle(sock)
    target = sock.gets.to_s.split(" ", 3)[1]
    headers = {}
    while (h = sock.gets) && h != "\r\n"
      k, v = h.split(":", 2)
      headers[k.strip.downcase] = v.strip
    end
    body = sock.read(headers["content-length"].to_i)
    @seen << Seen.new(target, headers, body)
    @serve.call(Reply.new(sock))
  rescue IOError, SystemCallError
    nil
  ensure
    sock.close unless sock.closed?
  end
end

class StreamTest < Minitest::Test
  def lobby(**kw, &serve)
    @lobby = StreamLobby.new(&serve)
    Heaven::Client.new(api_key: "heaven1-test-key", base_url: @lobby.url, **kw)
  end

  def teardown = @lobby&.close

  def test_output_arrives_before_the_command_ends
    read = Queue.new
    ended = false
    client = lobby do |r|
      r.begin_stream.out("stdout", "building\n")
      read.pop # the command goes on until the client has its first output
      r.out("stdout", "done\n").line(exit_code: 0)
      ended = true
      r.finish
    end
    got = []
    status = client.exec_stream("blog", "make") do |stream, data|
      refute ended, "the first output came only after the command ended" if got.empty?
      got << [stream, data]
      read << :go
    end
    assert_equal 0, status
    assert_equal [[:stdout, "building\n"], [:stdout, "done\n"]], got
    sent = @lobby.seen.first
    assert_equal "/v1/computer/exec", sent.target
    assert_equal "application/x-ndjson", sent.headers["accept"]
    assert_nil sent.headers["idempotency-key"]
    assert_equal({ "computer" => "blog", "command" => "make" }, JSON.parse(sent.body))
  end

  def test_channels_arrive_apart_as_bytes_and_a_nonzero_exit_is_the_answer
    binary = [0, 1, 0xff, 0xe2, 10].pack("C*")
    client = lobby do |r|
      r.begin_stream.out("stdout", binary).out("stderr", "warning: x\n")
      half = "#{JSON.generate(stdout: ['more'].pack('m0'))}\n"
      r.raw(half[0, 5]).raw(half[5..]) # a line split across chunks is read whole
      r.line(later: true) # a line this SDK does not know is skipped
      r.line(exit_code: 3).finish
    end
    out = StringIO.new("".b)
    err = StringIO.new("".b)
    assert_equal 3, client.exec_stream("blog", "make", out: out, err: err)
    assert_equal "#{binary}more".b, out.string
    assert_equal "warning: x\n", err.string
    assert_equal Encoding::BINARY, out.string.encoding
  end

  def test_a_cut_stream_is_unknown_and_never_sent_again
    client = lobby { |r| r.begin_stream.out("stdout", "half").cut }
    got = []
    e = assert_raises(Heaven::ExecStreamError) { client.exec_stream("blog", "deploy") { |_, d| got << d } }
    assert_equal ["half"], got
    assert_equal "unknown", e.kind
    assert_kind_of Heaven::UnknownOutcomeError, e
    refute e.from_heaven?
    assert_equal 1, @lobby.seen.size, "a command is never run again"
  end

  def test_a_stream_without_its_exit_status_or_with_a_line_that_cant_be_read_is_unknown
    [[{ stdout: "eA==" }], [{ stdout: "not base64!" }, { exit_code: 0 }], ["garbled"]].each do |lines|
      client = lobby do |r|
        r.begin_stream
        lines.each { |l| l.is_a?(String) ? r.raw("#{l}\n") : r.line(l) }
        r.finish
      end
      e = assert_raises(Heaven::ExecStreamError) { client.exec_stream("blog", "deploy", out: nil, err: nil) }
      refute e.from_heaven?, lines.inspect
      @lobby.close
    end
  end

  def test_the_lobbys_error_line_ends_the_stream_with_its_message
    message = "The connection closed before the command finished, so whether it ran is unknown. " \
              "Check the Computer before running it again."
    client = lobby { |r| r.begin_stream.out("stderr", "partial\n").line(error: message).finish }
    got = []
    e = assert_raises(Heaven::ExecStreamError) { client.exec_stream("blog", "deploy") { |s, _| got << s } }
    assert_equal [:stderr], got
    assert e.from_heaven?
    assert_equal message, e.message
    assert_equal "req-stream", e.heaven_request_id
    assert_equal 1, @lobby.seen.size
  end

  def test_a_refusal_before_the_stream_is_the_ordinary_error_sent_once
    paused = JSON.generate(version: 1, error: { kind: "conflict", message: "blog is paused. Run `resume blog` first.",
                                                action: { command: "resume", line: "resume blog" } })
    busy = JSON.generate(version: 1, error: { kind: "busy", message: "The host is busy, so the command did not run." })
    [[409, paused, "application/json", Heaven::ConflictError],
     [429, busy, "application/json", Heaven::BusyError],
     [502, "<html>bad gateway</html>", "text/html", Heaven::UnknownOutcomeError]].each do |status, body, type, cls|
      client = lobby { |r| r.refuse(status, body, type) }
      e = assert_raises(Heaven::Error) { client.exec_stream("blog", "make") { flunk "no output" } }
      assert_instance_of cls, e # a proxy's 502: the command may have started
      assert_equal 1, @lobby.seen.size, "#{status} was sent again"
      @lobby.close
    end
  end

  def test_break_or_an_error_in_the_block_ends_the_request
    [:break, :raise].each do |how|
      gone = Queue.new
      client = lobby do |r|
        r.begin_stream
        300.times do |i|
          r.out("stdout", "line #{i}\n")
          sleep 0.02
        end
      rescue IOError, SystemCallError
        gone << true # the client left: the lobby stops the command
      end
      if how == :break
        result = client.exec_stream("blog", "tail -f log") { |_, d| break d }
        assert_equal "line 0\n", result
      else
        assert_raises(ArgumentError) { client.exec_stream("blog", "tail -f log") { raise ArgumentError, "stop" } }
      end
      assert gone.pop(timeout: 10), "#{how}: the request did not end"
      @lobby.close
    end
  end

  def test_the_stream_has_its_own_timeout_apart_from_other_requests
    # The client's short timeout for other requests does not cut it.
    client = lobby(timeout: 0.2) do |r|
      r.begin_stream.out("stdout", "a")
      sleep 0.6
      r.line(exit_code: 0).finish
    end
    assert_equal 0, client.exec_stream("blog", "sleep 1", out: nil)
    @lobby.close

    release = Queue.new
    quiet = lobby do |r|
      r.begin_stream.out("stdout", "a")
      release.pop(timeout: 20)
    end
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    e = assert_raises(Heaven::ExecStreamError) { quiet.exec_stream("blog", "sleep 600", out: nil, timeout: 0.5) }
    assert_match(/timeout/, e.message)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
    release << :done
  end

  def test_large_input_goes_as_the_request_body
    client = lobby { |r| r.begin_stream.line(exit_code: 0).finish }
    data = ("\0" * (1 << 20)) + "x"
    assert_equal 0, client.exec_stream("blog", "tar xf -", stdin: data)
    sent = @lobby.seen.first
    assert_equal "/v1/computer/exec?computer=blog&command=tar+xf+-", sent.target
    assert_equal "application/octet-stream", sent.headers["content-type"]
    assert_equal data.bytesize, sent.body.bytesize
  end
end
