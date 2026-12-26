# frozen_string_literal: true

require "ipaddr"
require "json"
require "net/http"
require "pathname"
require "securerandom"
require "time"
require "uri"

module Heaven
  # The time that waits are measured with. Tests replace it.
  module Clock # :nodoc:
    def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    def self.sleep(seconds) = Kernel.sleep(seconds)
  end

  # A client for Linux sandboxes. Use #sandboxes.
  class Client
    DEFAULT_DOMAIN = "heaven.dev"

    # A sandbox's files are answered as raw bytes and get more time.
    FILES = %r{\A/v2/sandboxes/[A-Za-z0-9_-]{1,64}/files\z}
    # The longest wait between two tries, in seconds.
    MAX_RETRY = 60
    # How long a wait, a stream or a copy goes on without an answer, to
    # outlast a lost connection or a release of Heaven, in seconds.
    RECONNECT = 300
    # The most connections that are kept open between calls, one for each
    # command that can run at once.
    POOL = 16
    # A kept connection that was not used for this long is not used again,
    # in seconds. A router may have forgotten it.
    IDLE = 90
    # The same request can be sent again. +error+ is for the last try.
    Again = Struct.new(:error)
    # A kept connection closed before its answer. The request goes again at
    # once on a new connection.
    STALE = Object.new.freeze
    private_constant :FILES, :MAX_RETRY, :POOL, :IDLE, :Again, :STALE

    attr_reader :base_url, :timeout, :open_timeout, :max_retries, :sandboxes

    # [api_key] a project key. Defaults to HEAVEN_API_KEY. A client without a
    #           key or address uses the project saved by hvn auth login.
    # [domain] defaults to HEAVEN_DOMAIN, else heaven.dev.
    # [base_url] the whole origin, instead of +domain+. http:// is accepted
    #            only for a loopback address in tests.
    # [timeout] seconds for one answer, before any wait that the request asks
    #           for. Defaults to 90 for sandbox files and 60 otherwise.
    # [open_timeout] seconds to connect, TLS included.
    # [max_retries] how many more times a request is sent when Heaven is busy
    #               or restarting, or when the connection is lost. Defaults
    #               to 5, which outlasts a restart of the API. A change
    #               always carries the same idempotency key, so it is never
    #               done twice. Waits, streams and copies that have begun go on
    #               for up to 5 minutes.
    #
    # A client keeps a few connections open between calls and can be used by
    # several threads at once. #close closes them.
    def initialize(api_key: nil, domain: nil, base_url: nil, timeout: nil, open_timeout: 10, max_retries: 5)
      # A key read from a file often ends in a newline. An error about any
      # other character must not repeat the key.
      key = (api_key || ENV["HEAVEN_API_KEY"])&.strip
      if key&.match?(/[^!-~]/)
        raise ArgumentError, "The project key has a space or another character that keys do not have. Copy the key again."
      end
      if key.nil? && domain.nil? && base_url.nil?
        base_url, key, @project = project_login
      elsif key.to_s.empty?
        raise ArgumentError, "Pass api_key: or set HEAVEN_API_KEY."
      end

      base_url ||= "https://#{domain || ENV.fetch('HEAVEN_DOMAIN', nil) || DEFAULT_DOMAIN}"
      @origin = checked_origin(base_url)
      @base_url = @origin.to_s.chomp("/")
      @about = self.class.about(ENV)
      @api_key = key
      @timeout = timeout || 60
      @file_timeout = timeout || 90
      @open_timeout = open_timeout
      @max_retries = max_retries
      @idle = []
      @idle_lock = Mutex.new
      @pid = Process.pid
      @sandboxes = Sandboxes.new(self)
    end

    # Close the connections that are kept open. The client can still be
    # used and opens new ones.
    def close
      @idle_lock.synchronize do
        idle = Process.pid == @pid ? @idle : []
        @idle = []
        idle
      end.each { finish(_1) }
      nil
    end

    # The key never appears.
    def inspect = "#<#{self.class.name} base_url=#{@base_url.inspect}>"
    alias to_s inspect

    # A new key for a change. Make it before you send the change, and save it
    # if you may need to send it again. A key belongs to one change. Never use
    # it for another one, or in two programs at the same time.
    def self.new_idempotency_key = SecureRandom.uuid

    # The headers that say which SDK, system, Ruby and coding agent send a
    # request, or only the SDK after DO_NOT_TRACK.
    def self.about(env) # :nodoc:
      sdk = "heaven-ruby/#{VERSION}"
      return { "User-Agent" => sdk, "DNT" => "1" } unless ["", "0"].include?(env["DO_NOT_TRACK"].to_s)

      agent = Contract::AGENTS.find { |variable, _| !env[variable].to_s.empty? }
      words = [RbConfig::CONFIG["host_os"], RbConfig::CONFIG["host_cpu"], "ruby/#{RUBY_VERSION}", agent&.last]
      { "User-Agent" => "#{sdk} (#{words.compact.join('; ')})" }
    end

    # Send one request and return its decoded answer, or raise a
    # Heaven::Error. Every other method is built on it.
    #
    # +path+ is an address of the API such as /v2/sandboxes. +body+ is sent as
    # JSON, and +content+ as raw bytes.
    #
    # +hold+ is how long Heaven may hold the answer. +remaining+ is what is
    # left of a wait, and raises when nothing is. +reconnect+ is how many
    # seconds to go on after +max_retries+ while no answer comes.
    #
    # +change+ is false for a POST that only reads, so that a lost answer
    # leaves nothing in doubt. With +idempotency_key+ false the request
    # carries no key, because it says itself how often it can be sent.
    def request(method, path, query: nil, body: nil, content: nil, idempotency_key: nil, hold: 0, remaining: nil,
                reconnect: 0, change: true)
      method = method.to_s.upcase
      files = FILES.match?(path.to_s)
      exchange(method, path, query, body, content, files: files, raw: files && method == "GET", hold: hold,
                                                   idempotency_key: idempotency_key, remaining: remaining,
                                                   reconnect: reconnect, change: change)
    end

    # Send a request of the generated contract. The options are those of
    # #request. The request says how long Heaven may hold the answer, and
    # whether it only reads, which needs no key.
    #
    # +unsure+ says that an earlier request may have made this change. The
    # block makes the result of the answer. If that lacks something, a
    # KeyError, the error of a change still has its key.
    def call(request, hold: nil, idempotency_key: nil, remaining: nil, reconnect: 0, unsure: false, &result) # :nodoc:
      hold ||= request.query[:wait_seconds] || request.body&.dig(:wait_seconds) || 0
      reads = request.idempotency == "read"
      exchange(request.verb, request.path, request.query, request.body, request.content,
               files: request.raw || !request.content.nil?, raw: request.raw, hold: hold,
               idempotency_key: reads ? false : idempotency_key, remaining: remaining, reconnect: reconnect,
               change: !reads, unsure: unsure, &result)
    end

    private

    # +files+ is for a sandbox's files, which get more time. +raw+ says that
    # the answer is a file's bytes.
    def exchange(method, path, query, body, content, files:, raw:, hold:, idempotency_key:, remaining:, reconnect:,
                 change:, unsure: false, &result)
      type = { "GET" => Net::HTTP::Get, "POST" => Net::HTTP::Post, "PATCH" => Net::HTTP::Patch, "DELETE" => Net::HTTP::Delete }.fetch(method)
      query = query.to_h.compact.transform_keys(&:to_s)
      if @project
        raise ArgumentError, "Choose the project with hvn project use." unless [nil, @project].include?(query["project"])

        query["project"] = @project
      end
      target = checked_path(path)
      target += "?#{URI.encode_www_form(query)}" unless query.empty?
      headers = { "Authorization" => "Bearer #{@api_key}", "Accept" => "application/json", **@about }
      change = false if method == "GET"
      key = if method != "GET" && idempotency_key != false then idempotency_key || self.class.new_idempotency_key end
      headers["Idempotency-Key"] = key if key
      headers["Content-Type"] = "application/json" if body
      headers["Content-Type"] = "application/octet-stream" if content
      payload = body ? JSON.generate(body) : content
      timeout = (files ? @file_timeout : @timeout) + hold

      lost = nil
      # Whether a try so far may have made the change.
      doubt = unsure
      (0..).each do |attempt|
        send = lambda do |fresh|
          req = type.new(target, headers)
          req.body = payload if payload
          send_once(req, key, change, remaining ? [timeout, remaining.call].min : timeout, raw, fresh)
        end
        answer = send.call(false)
        if answer.equal?(STALE)
          # Heaven can have got the request before the connection closed. The
          # same key goes with it again, so it is never done twice.
          doubt ||= change
          answer = send.call(true)
        end
        return finished(answer, key, change, &result) unless answer.is_a?(Again)

        error = answer.error
        doubt ||= error.outcome_unknown?
        asked = error.retry_after_seconds || 0
        lost ||= Clock.now
        if asked > MAX_RETRY || (attempt >= @max_retries && Clock.now - lost >= reconnect)
          # The end of a wait explains a read that failed because of it.
          remaining&.call
          raise error
        end
        # Callers that were refused together must not come back together.
        delay = asked + ([0.5 * (2**[attempt, 4].min), 5.0].min * (0.5 + rand))
        Clock.sleep(remaining ? [delay, remaining.call].min : delay)
      end
    rescue Error => e
      # The last answer says why it failed, but not what an earlier try did.
      raise if !doubt || e.outcome_unknown?

      raise e.after_doubt(key), cause: e.cause
    end

    def finished(answer, key, change)
      block_given? ? yield(answer) : answer
    rescue KeyError
      raise unless change

      raise no_answer("Heaven's answer is not complete.", key, change)
    end

    # What a connection that fails or ends early raises.
    CONNECTION_ERRORS = [SystemCallError, IOError, SocketError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Zlib::Error].freeze
    # What a kept connection raises when the other end has closed it.
    CLOSED = [IOError, Errno::ECONNRESET, Errno::EPIPE, Errno::ECONNABORTED, OpenSSL::SSL::SSLError].freeze
    private_constant :CONNECTION_ERRORS, :CLOSED

    # Pin the project and origin of the browser approval saved by hvn.
    def project_login
      error = "Run hvn auth login or set HEAVEN_API_KEY."
      dir = ENV["XDG_CONFIG_HOME"]
      dir = File.join(Dir.home, ".config") if dir.to_s.empty?
      dir = ENV.fetch("LOCALAPPDATA") if File::ALT_SEPARATOR == "\\"
      root = Pathname.new(dir) / "heaven"
      raise ArgumentError unless root.absolute?
      host = begin
        (root / "hvn-host").read.strip
      rescue Errno::ENOENT
        (root / "project-host").read.strip
      end
      raise ArgumentError if host.include?("..") || !/\A[a-zA-Z0-9][a-zA-Z0-9.-]*(:[0-9]+)?\z/.match?(host)
      unless ["", host].include?(ENV["HEAVEN_DOMAIN"].to_s)
        error = "HEAVEN_DOMAIN differs from your hvn login. Run hvn auth login --host HOST."
        raise ArgumentError
      end
      path = root / "sign-in" / "#{host}.json"
      session = JSON.parse(path.read)
      raise ArgumentError unless session["id"].is_a?(String) && !session["id"].empty?
      raise ArgumentError unless /\Ahcli_[A-Za-z0-9_-]+\z/.match?(session["token"]) && Time.iso8601(session["expires_at"]) > Time.now

      error = "Run hvn project use to select a project."
      choice = JSON.parse(File.read("#{path}.project"))
      project = choice["project"]
      raise ArgumentError unless choice["session"] == session["id"] && /\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/.match?(project)
      unless ["", project].include?(ENV["HEAVEN_PROJECT_ID"].to_s)
        error = "HEAVEN_PROJECT_ID differs from the project selected with hvn project use."
        raise ArgumentError
      end
      ["https://#{host}", session["token"], project]
    rescue SystemCallError, JSON::ParserError, KeyError, ArgumentError, TypeError, NoMethodError
      raise ArgumentError, error, cause: nil
    end

    # A connection to the origin, started.
    def connect
      # No proxy for a loopback http:// origin, so a stray http_proxy
      # never carries the key in the clear. https:// tunnels through one.
      proxy = @origin.scheme == "http" ? nil : :ENV
      http = Net::HTTP.new(@origin.hostname, @origin.port, proxy)
      http.use_ssl = @origin.scheme == "https"
      http.open_timeout = @open_timeout
      http.ssl_timeout = @open_timeout if http.use_ssl?
      http.max_retries = 0 # Net::HTTP would resend an idempotent request itself.
      # Net::HTTP connects again by itself after this long, and when the
      # other end has closed the connection meanwhile.
      http.keep_alive_timeout = IDLE
      http.start
    end

    # A kept connection, the newest first. A child process after fork gets
    # none, so it never reads an answer meant for its parent.
    def checkout
      @idle_lock.synchronize do
        if @pid != Process.pid
          @idle = []
          @pid = Process.pid
        end
        @idle.pop
      end
    end

    def checkin(http)
      extra = @idle_lock.synchronize do
        next http unless @pid == Process.pid

        @idle.push(http)
        @idle.shift if @idle.size > POOL
      end
      finish(extra) if extra
    end

    def finish(http)
      http.finish if http.started?
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil
    end

    def send_once(req, key, change, timeout, raw, fresh)
      kept = fresh ? nil : checkout
      http = nil
      reusable = false
      # Without a connection nothing was sent, so nothing was changed.
      sent = false
      begin
        http = kept || connect
        sent = true
        http.read_timeout = timeout
        http.write_timeout = timeout
        res = http.request(req)
        text = res.body || ""
        # A whole answer came, but not one with Connection: close. Net::HTTP
        # would connect again by itself, and a failure then would look like
        # one of a kept connection.
        reusable = res.http_version.to_f >= 1.1 ? !res.connection_close? : res.connection_keep_alive?
      rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout
        return Again.new(no_answer("Heaven did not answer in time.", key, change && sent))
      rescue *CONNECTION_ERRORS => e
        return STALE if kept && CLOSED.any? { e.is_a?(_1) }

        return Again.new(no_answer("The connection to Heaven failed.", key, change && sent))
      ensure
        # A connection whose thread was stopped in the middle may hold half an
        # answer, so it is closed.
        if reusable
          checkin(http)
        elsif http
          finish(http)
        end
      end
      status = res.code.to_i
      return text.b if raw && status == 200

      answer = begin
        JSON.parse(text)
      rescue JSON::ParserError
        nil
      end
      ok = (200..299).cover?(status)
      return answer if ok && answer.is_a?(Hash)

      problem = Contract.problem(answer)
      if problem
        details = problem.to_h.except(:message, :idempotency_key, :outcome_unknown)
        # Heaven can have accepted a change before it failed, or say itself
        # that an earlier request may have made it.
        unknown = change && (status >= 500 || problem.code == "outcome_unknown" || answer["error"]["outcome_unknown"] == true)
        error = Error.new(problem.message, status: status, idempotency_key: key, outcome_unknown: unknown, **details)
        # This field alone says that the same request can be sent again.
        return Again.new(error) if error.retry_after_seconds

        raise error
      end
      # A proxy's page, or an answer that was cut short. Cloudflare answers 520
      # to 530 of its own while it cannot reach Heaven. Heaven's own refusals
      # have a body and were raised above.
      error = no_answer("HTTP #{status} came back without an answer from Heaven.", key, change, status)
      return Again.new(error) if ok || status >= 500

      raise error
    end

    # A read changed nothing, and nor did a request that was not sent. Another
    # change may have been made before its answer was lost.
    def no_answer(why, key, unknown, status = nil)
      after = if !unknown then "Try again in a moment."
              elsif key
                "The change may or may not have been made. Send it again with idempotency key #{key} to find out. " \
                "It is never made twice."
              else "It may or may not have arrived."
              end
      Error.new("#{why} #{after}", code: "no_answer", status: status, idempotency_key: key, outcome_unknown: unknown)
    end

    def checked_origin(base_url)
      uri = URI.parse(base_url.to_s)
      unless %w[https http].include?(uri.scheme) && uri.host && !uri.host.empty? && uri.userinfo.nil? &&
             ["", "/"].include?(uri.path) && uri.query.nil? && uri.fragment.nil?
        raise ArgumentError, "base_url must be an origin, https://HOST[:PORT], not #{base_url.inspect}."
      end
      if uri.scheme == "http" && !loopback?(uri.hostname)
        raise ArgumentError, "http:// would send the credential in the clear; use https:// " \
                             "(http:// is for loopback tests)."
      end
      URI.parse("#{uri.scheme}://#{uri.host}:#{uri.port}")
    rescue URI::InvalidURIError
      raise ArgumentError, "base_url must be an origin, https://HOST[:PORT], not #{base_url.inspect}."
    end

    def loopback?(host)
      host == "localhost" || IPAddr.new(host).loopback?
    rescue IPAddr::Error
      false
    end

    # A path on the client's own origin.
    def checked_path(path)
      path = path.to_s
      if !path.start_with?("/") || path.start_with?("//") || path.match?(/[?#\\@%\x00-\x20\x7f]/) ||
         path.split("/").any? { %w[. ..].include?(_1) }
        raise ArgumentError, "#{path.inspect} is not a path on the origin, such as /v2/sandboxes."
      end
      path
    end
  end
end
