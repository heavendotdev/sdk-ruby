# frozen_string_literal: true

require "openssl"
require "rbconfig"
require "tmpdir"
require_relative "test_helper"

# A client keeps a few connections open between calls and never mixes up
# their answers.
class ConnectionTest < HeavenTest
  # Each answer names the request it is for, so a mixed-up one shows.
  def echo(**options)
    serve(**options) { |r| [200, { "key" => r.key, "n" => r.json&.fetch("n") }] }
  end

  def call(client, number, key = Heaven.new_idempotency_key)
    answer = client.request("POST", "/v2/echo", body: { n: number }, idempotency_key: key)
    assert_equal({ "key" => key, "n" => number }, answer)
  end

  # Real time, for what the other end of a socket does.
  def eventually(what)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    sleep 0.01 until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert yield, what
  end

  def test_calls_one_after_another_use_one_connection
    client, fake = echo
    50.times { call(client, _1) }
    assert_equal [50, 1], [fake.seen.size, fake.connections]
  end

  def test_threads_at_once_never_read_each_others_answers
    client, fake = echo
    16.times.map { |t| Thread.new { 40.times { |i| call(client, (t * 100) + i) } } }.each(&:join)
    assert_equal 640, fake.seen.size
    assert_operator fake.connections, :<=, 16

    # More threads than connections that are kept.
    24.times.map { |t| Thread.new { 10.times { |i| call(client, (t * 100) + i) } } }.each(&:join)
    assert_operator client.instance_variable_get(:@idle).size, :<=, 16
  end

  def test_an_idle_connection_that_the_server_closed_is_replaced_without_a_retry
    client, fake = echo(max_retries: 0)
    call(client, 1)
    fake.hang_up
    sleep 0.05 # the end of the connection reaches the client
    call(client, 2)
    assert_equal [2, 2], [fake.seen.size, fake.connections]
  end

  def test_a_kept_connection_lost_after_the_server_got_the_request_is_tried_once_more_with_the_same_key
    lost = 1
    client, fake = serve(max_retries: 0) do |r|
      next :drop if r.json["n"] == 2 && (lost -= 1).zero?

      [200, { "key" => r.key, "n" => r.json["n"] }]
    end
    call(client, 1)
    call(client, 2, "the-same")
    assert_equal [nil, "the-same", "the-same"], fake.seen.map { _1.key unless _1.json["n"] == 1 }
    assert_equal [1, 1, 2], fake.seen.map(&:connection)
    assert_equal fake.seen[1].at, fake.seen[2].at, "it waited"
  end

  def test_a_connection_that_heaven_closes_is_not_kept
    answers = [[200, { "n" => 1 }, :close], :drop]
    client, fake = serve(max_retries: 0) { answers.shift }
    client.request("GET", "/v2/project")
    # The next call is on a new connection, so a lost answer is no reason to
    # send it again at once.
    assert_fails(code: "no_answer") { client.request("GET", "/v2/project") }
    assert_equal [1, 2], fake.seen.map(&:connection)
  end

  def test_close_closes_the_kept_connections
    client, fake = echo
    call(client, 1)
    assert_nil client.close
    eventually("the server saw the end") { fake.instance_variable_get(:@open).empty? }
    call(client, 2)
    assert_equal 2, fake.connections
  end

  def test_a_kept_connection_is_not_used_after_90_idle_seconds
    client, = echo
    http = client.send(:connect)
    assert_equal [90, 0], [http.keep_alive_timeout, http.max_retries]
  ensure
    http&.finish
  end

  def test_a_child_process_never_uses_its_parents_connections
    skip "no fork here" unless Process.respond_to?(:fork)

    client, fake = echo
    call(client, 1)
    reader, writer = IO.pipe
    child = fork do
      reader.close
      ok = (1..20).all? do |i|
        answer = client.request("POST", "/v2/echo", body: { n: 1000 + i }, idempotency_key: "child-#{i}")
        answer == { "key" => "child-#{i}", "n" => 1000 + i }
      end
      writer.write(ok ? "ok" : "mixed")
      writer.close
      exit!(0)
    end
    writer.close
    20.times { call(client, 2 + _1) }
    Process.wait(child)
    assert_equal "ok", reader.read
    parent, child = fake.seen.partition { _1.json["n"] < 1000 }
    assert_equal [1], parent.map(&:connection).uniq, "the parent lost its connection"
    refute_includes child.map(&:connection), 1
  ensure
    reader&.close
  end

  def test_an_https_origin_keeps_its_connection_through_a_proxy_with_a_password_and_no_proxy_skips_it
    Dir.mktmpdir do |dir|
      context = tls(dir)
      server = TCPServer.new("127.0.0.1", 0)
      heaven = TlsHeaven.new(server, context)
      proxy = TunnelProxy.new
      # Net::HTTP never sends a loopback address through a proxy, so the name
      # is one that only the proxy knows.
      origin = "https://heaven.test:#{server.addr[1]}"
      env = { "SSL_CERT_FILE" => File.join(dir, "ca.pem"), "http_proxy" => "http://user:p%40ss@127.0.0.1:#{proxy.port}",
              "no_proxy" => nil, "NO_PROXY" => nil, "HTTP_PROXY" => nil, "https_proxy" => nil, "HTTPS_PROXY" => nil }
      assert_equal "3", run_child(env, origin)
      assert_equal [["CONNECT heaven.test:#{server.addr[1]} HTTP/1.1", "Basic #{["user:p@ss"].pack('m0')}"]], proxy.seen
      assert_equal 1, heaven.connections

      # Without the proxy the name leads nowhere.
      assert_equal "no_answer", run_child(env.merge("no_proxy" => "heaven.test"), origin)
      assert_equal [1, 1], [proxy.seen.size, heaven.connections]
    ensure
      proxy&.close
      server&.close
    end
  end

  private

  # A CA and a certificate for heaven.test, signed by it.
  def tls(dir)
    ca_key = OpenSSL::PKey::EC.generate("prime256v1")
    ca = certificate("CN=Heaven test CA", ca_key, ca_key, nil) do |cert, ext|
      cert.add_extension(ext.create_extension("basicConstraints", "CA:TRUE", true))
      cert.add_extension(ext.create_extension("keyUsage", "keyCertSign,cRLSign", true))
    end
    key = OpenSSL::PKey::EC.generate("prime256v1")
    leaf = certificate("CN=heaven.test", key, ca_key, ca) do |cert, ext|
      cert.add_extension(ext.create_extension("subjectAltName", "DNS:heaven.test", false))
    end
    File.write(File.join(dir, "ca.pem"), ca.to_pem)
    context = OpenSSL::SSL::SSLContext.new
    context.cert = leaf
    context.key = key
    context
  end

  def certificate(subject, key, signer, issuer)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = rand(1 << 60)
    cert.subject = OpenSSL::X509::Name.parse(subject)
    cert.issuer = issuer ? issuer.subject : cert.subject
    cert.public_key = key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    ext = OpenSSL::X509::ExtensionFactory.new(issuer || cert, cert)
    yield cert, ext
    cert.sign(signer, OpenSSL::Digest.new("SHA256"))
    cert
  end

  # Three calls from another Ruby, which reads SSL_CERT_FILE when it starts.
  def run_child(env, origin)
    lib = File.dirname($LOADED_FEATURES.find { _1.end_with?("/heaven.rb") })
    program = 'require "heaven"; c = Heaven::Client.new(api_key: "k", base_url: ARGV[0], max_retries: 0); ' \
              'begin; print 3.times.count { c.request("GET", "/v2/project") == { "ok" => true } }; ' \
              'rescue Heaven::Error => e; print e.code; end'
    out = IO.popen(env, [RbConfig.ruby, "-I", lib, "-e", program, origin], err: %i[child out], &:read)
    assert_predicate $?, :success?, out # rubocop:disable Style/SpecialGlobalVars
    out
  end

  # Answers {"ok": true} over TLS on kept connections.
  class TlsHeaven
    attr_reader :connections

    def initialize(server, context)
      @connections = 0
      @thread = Thread.new do
        loop do
          tls = OpenSSL::SSL::SSLSocket.new(server.accept, context)
          tls.sync_close = true
          @connections += 1
          Thread.new(tls) { serve(_1) }
        end
      rescue IOError, SystemCallError
        nil
      end
    end

    def serve(tls)
      tls.accept
      while tls.gets
        length = 0
        while (line = tls.gets) && line != "\r\n"
          length = line.split(":", 2)[1].to_i if line.downcase.start_with?("content-length:")
        end
        tls.read(length) if length.positive?
        tls.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\n\r\n{\"ok\":true}")
      end
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil
    ensure
      tls.close
    end
  end

  # An HTTP proxy that only tunnels, and records each CONNECT with its
  # credentials.
  class TunnelProxy
    attr_reader :seen

    def initialize
      @server = TCPServer.new("127.0.0.1", 0)
      @seen = []
      @thread = Thread.new do
        loop { Thread.new(@server.accept) { tunnel(_1) } }
      rescue IOError, SystemCallError
        nil
      end
    end

    def port = @server.addr[1]

    def close = @server.close

    private

    def tunnel(client)
      request = client.gets.strip
      auth = nil
      while (line = client.gets) && line != "\r\n"
        name, value = line.split(":", 2)
        auth = value.strip if name.casecmp?("proxy-authorization")
      end
      @seen << [request, auth]
      port = request.split[1].split(":").last
      upstream = TCPSocket.new("127.0.0.1", port.to_i)
      client.write("HTTP/1.1 200 Connection established\r\n\r\n")
      pumps = [[client, upstream], [upstream, client]].map do |from, to|
        Thread.new do
          IO.copy_stream(from, to)
        rescue IOError, SystemCallError
          nil
        ensure
          to.close_write rescue nil # rubocop:disable Style/RescueModifier
        end
      end
      pumps.each(&:join)
    rescue IOError, SystemCallError
      nil
    ensure
      client.close
      upstream&.close
    end
  end
end
