# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

# Uploads and downloads against a loopback stand-in that moves files as
# the lobby's /v1/computer/exec does (internal/lobby/remote_files.go): an
# upload is the request body, streamed (chunked), answered {path, bytes}
# once whole, and refused before its bytes are read when it can be
# (Expect: 100-continue); a download is the file's bytes, chunked, and one
# the host cut short ends without its last chunk, never as a whole file.
class FileLobby
  Seen = Struct.new(:method, :query, :headers, :body)

  attr_reader :files, :seen
  attr_accessor :script # replies to take first: :busy, :lose_answer, :cut_upload, :cut_download, :proxy_502

  def initialize
    @files = {}
    @seen = []
    @script = []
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
    method, target, = sock.gets.to_s.split(" ", 3)
    headers = {}
    while (h = sock.gets) && h != "\r\n"
      k, v = h.split(":", 2)
      headers[k.strip.downcase] = v.strip
    end
    uri = URI.parse(target)
    query = URI.decode_www_form(uri.query || "").to_h
    seen = Seen.new(method, query, headers, nil)
    @seen << seen
    step = @script.shift
    return refuse(sock, 429, "busy", "The host is busy.") if step == :busy
    return refuse(sock, 502, nil, nil) if step == :proxy_502
    return refuse(sock, 404, "not_found", "No Computer named #{query['computer']}.") if query["computer"] == "missing"

    if method == "POST"
      if query["upload"].start_with?("/root/")
        return refuse(sock, 403, "denied", "Could not write #{query['upload']}: permission denied.")
      end

      sock.write("HTTP/1.1 100 Continue\r\n\r\n") if headers["expect"] == "100-continue"
      if step == :cut_upload
        sock.readpartial(10) # some of the body, then the connection breaks
        return
      end
      seen.body = read_chunked(sock)
      return if step == :lose_answer # placed, but the answer never arrives

      @files[query["upload"]] = seen.body
      reply(sock, 200, JSON.generate({ "version" => 1, "data" => { "path" => query["upload"], "bytes" => seen.body.bytesize } }))
    else
      data = @files[query["download"]]
      return refuse(sock, 404, "not_found", "Could not read #{query['download']}: no such file or directory.") unless data

      sock.write("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
      half = data.bytesize / 2
      [data.byteslice(0, half), data.byteslice(half..)].each_with_index do |part, i|
        return if step == :cut_download && i == 1 # the host stopped: no last chunk

        sock.write(part.bytesize.to_s(16), "\r\n", part, "\r\n") unless part.empty?
      end
      sock.write("0\r\n\r\n")
    end
  rescue IOError, SystemCallError
    nil
  ensure
    sock.close unless sock.closed?
  end

  def read_chunked(sock)
    body = "".b
    loop do
      size = sock.gets.to_s.strip.to_i(16)
      break sock.gets if size.zero?

      body << sock.read(size)
      sock.gets
    end
    body
  end

  def refuse(sock, status, kind, message)
    body = kind ? JSON.generate({ "version" => 1, "error" => { "kind" => kind, "message" => message } }) : "<html>bad gateway</html>"
    reply(sock, status, body)
  end

  def reply(sock, status, body)
    sock.write("HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nHeaven-Request-Id: req-files\r\n" \
               "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
  end
end

class FilesTest < HeavenTest
  BINARY = (0..255).map(&:chr).join.b * 300 # every byte value, 75 KiB

  def setup
    @lobby = FileLobby.new
    @client = client(@lobby)
  end

  def teardown = @lobby.close

  def test_binary_and_empty_files_go_up_and_come_back_whole
    up = @client.upload("my-site", "/srv/blob", BINARY, mode: 0o640)
    assert_equal ["/srv/blob", BINARY.bytesize], [up.path, up.bytes]
    req = @lobby.seen.last
    assert_equal({ "computer" => "my-site", "upload" => "/srv/blob", "mode" => "0640" }, req.query)
    assert_equal ["application/octet-stream", "chunked", "100-continue"],
                 req.headers.values_at("content-type", "transfer-encoding", "expect")
    assert_equal "Bearer #{KEY}", req.headers["authorization"]
    refute req.headers.key?("idempotency-key")

    out = StringIO.new("".b)
    assert_equal BINARY.bytesize, @client.download("my-site", "/srv/blob", out)
    assert_equal BINARY, out.string
    assert_equal({ "computer" => "my-site", "download" => "/srv/blob" }, @lobby.seen.last.query)

    assert_equal 0, @client.upload("my-site", "/srv/empty", "").bytes
    assert_equal "".b, @lobby.files["/srv/empty"]
    Dir.mktmpdir do |dir|
      assert_equal 0, @client.download_file("my-site", "/srv/empty", File.join(dir, "empty"))
      assert_equal "", File.binread(File.join(dir, "empty"))
    end
  end

  def test_local_files_stream_both_ways
    Dir.mktmpdir do |dir|
      src = File.join(dir, "app.tar")
      File.binwrite(src, BINARY)
      @client.upload_file("my-site", src, "/srv/app.tar", mode: "0600")
      assert_equal BINARY, @lobby.files["/srv/app.tar"]
      dest = File.join(dir, "copy.tar")
      assert_equal BINARY.bytesize, @client.download_file("my-site", "/srv/app.tar", dest)
      assert_equal BINARY, File.binread(dest)
      assert_equal [], Dir.children(dir) - %w[app.tar copy.tar] # no part file left
    end
  end

  def test_a_pipe_is_read_once_as_it_is_sent
    r, w = IO.pipe
    writer = Thread.new do
      3.times { w.write(BINARY) }
      w.close
    end
    assert_equal BINARY.bytesize * 3, @client.upload("my-site", "/srv/piped", r).bytes
    writer.join
    assert_equal BINARY * 3, @lobby.files["/srv/piped"]
  end

  def test_a_refusal_is_raised_before_any_byte_is_read
    r, w = IO.pipe
    w.write("never read")
    e = assert_raises(Heaven::NotFoundError) { @client.upload("missing", "/srv/x", r) }
    assert_equal [404, "req-files"], [e.status, e.heaven_request_id]
    assert_equal "never read", r.read_nonblock(100) # the pipe was left as it was
    assert_raises(Heaven::DeniedError) { @client.upload("my-site", "/root/x", "data") }
    assert_equal 2, @lobby.seen.size
  end

  def test_an_upload_whose_answer_is_lost_is_sent_again_from_a_source_that_rewinds
    @lobby.script = [:lose_answer]
    io = StringIO.new("skip:#{BINARY}")
    io.read(5) # an IO is sent from where it stands
    assert_equal BINARY.bytesize, @client.upload("my-site", "/srv/again", io).bytes
    assert_equal BINARY, @lobby.files["/srv/again"]
    assert_equal 2, @lobby.seen.size
  end

  def test_a_pipe_whose_answer_is_lost_is_unknown_and_never_sent_again
    @lobby.script = [:lose_answer]
    r, w = IO.pipe
    writer = Thread.new do
      w.write(BINARY)
      w.close
    end
    e = assert_raises(Heaven::UnknownOutcomeError) { @client.upload("my-site", "/srv/once", r) }
    writer.join
    assert_includes e.message, "sent whole"
    assert_equal 1, @lobby.seen.size
  end

  def test_a_pipe_cut_short_leaves_the_file_unchanged_and_is_never_sent_again
    @lobby.files["/srv/old"] = "old"
    @lobby.script = [:cut_upload]
    r, w = IO.pipe
    # Far more than a machine buffers between the client and the server (a
    # loopback connection takes a few MiB, more on a busy machine), so the
    # cut always comes before the end. Made as it is read: 75 MiB.
    writer = Thread.new do
      1024.times { w.write(BINARY) }
    rescue IOError, SystemCallError
      nil
    ensure
      w.close
    end
    e = assert_raises(Heaven::UnavailableError) { @client.upload("my-site", "/srv/old", r) }
    r.close
    writer.join
    assert_includes e.message, "cut short"
    assert_includes e.message, "unchanged"
    assert_equal "old", @lobby.files["/srv/old"]
    assert_equal 1, @lobby.seen.size
  end

  def test_heavens_busy_before_any_byte_is_sent_again_even_from_a_pipe
    @lobby.script = [:busy]
    r, w = IO.pipe
    w.write("abc")
    w.close
    assert_equal 3, @client.upload("my-site", "/srv/busy", r).bytes
    assert_equal [0.5], @slept
  end

  def test_a_download_cut_short_keeps_the_bytes_that_arrived_and_says_how_many
    @lobby.files["/srv/big"] = BINARY
    @lobby.script = [:cut_download]
    out = StringIO.new("".b)
    e = assert_raises(Heaven::DownloadCutError) { @client.download("my-site", "/srv/big", out) }
    assert_equal BINARY.bytesize / 2, e.bytes
    assert_equal BINARY.byteslice(0, e.bytes), out.string
    assert_kind_of Heaven::UnavailableError, e
    assert_equal 1, @lobby.seen.size # bytes were written: never sent again into the same IO
  end

  def test_a_file_download_cut_short_starts_over_and_never_leaves_a_partial_file
    @lobby.files["/srv/big"] = BINARY
    Dir.mktmpdir do |dir|
      dest = File.join(dir, "big")
      @lobby.script = [:cut_download]
      assert_equal BINARY.bytesize, @client.download_file("my-site", "/srv/big", dest)
      assert_equal BINARY, File.binread(dest)

      File.binwrite(dest, "kept")
      File.chmod(0o640, dest)
      @lobby.script = %i[cut_download cut_download cut_download]
      assert_raises(Heaven::DownloadCutError) { @client.download_file("my-site", "/srv/big", dest) }
      assert_equal "kept", File.binread(dest)
      assert_equal ["big"], Dir.children(dir)

      assert_raises(Heaven::NotFoundError) { @client.download_file("my-site", "/srv/nope", dest) }
      assert_equal "kept", File.binread(dest)
      assert_equal ["big"], Dir.children(dir)

      @client.download_file("my-site", "/srv/big", dest)
      assert_equal 0o640, File.stat(dest).mode & 0o777 # a replaced file keeps its permissions
    end
  end

  def test_a_proxys_answer_to_a_download_is_sent_again
    @lobby.files["/srv/f"] = "data"
    @lobby.script = [:proxy_502]
    out = StringIO.new("".b)
    assert_equal 4, @client.download("my-site", "/srv/f", out)
    assert_equal "data", out.string
  end

  def test_a_destination_that_fails_is_its_own_error
    @lobby.files["/srv/f"] = BINARY
    full = Object.new
    def full.write(_) = raise(Errno::ENOSPC)
    assert_raises(Errno::ENOSPC) { @client.download("my-site", "/srv/f", full) }
    assert_equal 1, @lobby.seen.size
  end

  def test_arguments_are_checked_before_anything_is_sent
    assert_raises(ArgumentError) { @client.upload("my-site", "/srv/x", 42) }
    assert_raises(ArgumentError) { @client.upload("my-site", "", "x") }
    assert_raises(ArgumentError) { @client.upload("my-site", "/srv/x", "x", mode: "rw-r--r--") }
    assert_raises(ArgumentError) { @client.upload("my-site", "/srv/x", "x", mode: 0o17777) }
    assert_raises(ArgumentError) { @client.download("my-site", "/srv/x", "not an IO") }
    assert_empty @lobby.seen
  end
end
