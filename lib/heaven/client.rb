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
    # The same request can be sent again. +error+ is for the last try.
    Again = Struct.new(:error)
    private_constant :FILES, :MAX_RETRY, :Again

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
    #               or restarting, or when the connection is lost. A change
    #               always carries the same idempotency key, so it is never
    #               done twice.
    def initialize(api_key: nil, domain: nil, base_url: nil, timeout: nil, open_timeout: 10, max_retries: 3)
      key = api_key || ENV["HEAVEN_API_KEY"]
      if key.nil? && domain.nil? && base_url.nil?
        base_url, key, @project = project_login
      elsif key.to_s.empty?
        raise ArgumentError, "Pass api_key: or set HEAVEN_API_KEY."
      end

      base_url ||= "https://#{domain || ENV.fetch('HEAVEN_DOMAIN', nil) || DEFAULT_DOMAIN}"
      @origin = checked_origin(base_url)
      @base_url = @origin.to_s.chomp("/")
      @api_key = key
      @timeout = timeout || 60
      @file_timeout = timeout || 90
      @open_timeout = open_timeout
      @max_retries = max_retries
      @sandboxes = Sandboxes.new(self)
    end

    # The key never appears.
    def inspect = "#<#{self.class.name} base_url=#{@base_url.inspect}>"
    alias to_s inspect

    # A new key for a change. Make it before you send the change, and save it
    # if you may need to send it again.
    def self.new_idempotency_key = SecureRandom.uuid

    # Send one request and return its decoded answer, or raise a
    # Heaven::Error. Every other method is built on it.
    #
    # +path+ is an address of the API such as /v2/sandboxes. +body+ is sent as
    # JSON, and +content+ as raw bytes.
    #
    # +hold+ is how long Heaven may hold the answer. +remaining+ is what is
    # left of a wait, and raises when nothing is.
    def request(method, path, query: nil, body: nil, content: nil, idempotency_key: nil, hold: 0, remaining: nil)
      method = method.to_s.upcase
      type = { "GET" => Net::HTTP::Get, "POST" => Net::HTTP::Post, "PATCH" => Net::HTTP::Patch, "DELETE" => Net::HTTP::Delete }.fetch(method)
      query = query.to_h.compact.transform_keys(&:to_s)
      if @project
        raise ArgumentError, "Choose the project with hvn project use." unless [nil, @project].include?(query["project"])

        query["project"] = @project
      end
      target = checked_path(path)
      target += "?#{URI.encode_www_form(query)}" unless query.empty?
      headers = { "Authorization" => "Bearer #{@api_key}", "Accept" => "application/json",
                  "User-Agent" => "heaven-ruby/#{VERSION} ruby/#{RUBY_VERSION}" }
      key = method == "GET" ? nil : idempotency_key || self.class.new_idempotency_key
      headers["Idempotency-Key"] = key if key
      headers["Content-Type"] = "application/json" if body
      headers["Content-Type"] = "application/octet-stream" if content
      payload = body ? JSON.generate(body) : content
      files = FILES.match?(path)
      timeout = (files ? @file_timeout : @timeout) + hold

      (0..).each do |attempt|
        req = type.new(target, headers)
        req.body = payload if payload
        result = send_once(req, key, remaining ? [timeout, remaining.call].min : timeout, files && method == "GET")
        return result unless result.is_a?(Again)

        error = result.error
        asked = error.retry_after_seconds || 0
        if attempt >= @max_retries || asked > MAX_RETRY
          # The end of a wait explains a read that failed because of it.
          remaining&.call
          raise error
        end
        # Callers that were refused together must not come back together.
        delay = asked + ([0.5 * (2**attempt), 5.0].min * (0.5 + rand))
        Clock.sleep(remaining ? [delay, remaining.call].min : delay)
      end
    end

    private

    # What a connection that fails or ends early raises.
    CONNECTION_ERRORS = [SystemCallError, IOError, SocketError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Zlib::Error].freeze
    private_constant :CONNECTION_ERRORS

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
    def connect(read_timeout)
      # No proxy for a loopback http:// origin, so a stray http_proxy
      # never carries the key in the clear. https:// tunnels through one.
      proxy = @origin.scheme == "http" ? nil : :ENV
      http = Net::HTTP.new(@origin.hostname, @origin.port, proxy)
      http.use_ssl = @origin.scheme == "https"
      http.open_timeout = @open_timeout
      http.ssl_timeout = @open_timeout if http.use_ssl?
      http.read_timeout = read_timeout
      http.write_timeout = read_timeout
      http.max_retries = 0 # Net::HTTP would resend an idempotent request itself.
      http.start
    end

    def send_once(req, key, timeout, raw)
      http = nil
      begin
        http = connect(timeout)
        res = http.request(req)
        text = res.body || ""
      rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout
        return Again.new(no_answer("Heaven did not answer in time.", key))
      rescue *CONNECTION_ERRORS
        return Again.new(no_answer("The connection to Heaven failed.", key))
      ensure
        http.finish if http&.started?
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

      problem = answer["error"] if answer.is_a?(Hash)
      if problem.is_a?(Hash) && problem["code"].is_a?(String) && problem["message"].is_a?(String)
        details = %i[field permission state run limit missing_micros retry_after_seconds].to_h { [_1, problem[_1.to_s]] }
        error = Error.new(problem["message"], code: problem["code"], status: status, idempotency_key: key, **details)
        # This field alone says that the same request can be sent again.
        return Again.new(error) if error.retry_after_seconds

        raise error
      end
      # A proxy's page, or an answer that was cut short.
      error = no_answer("HTTP #{status} came back without an answer from Heaven.", key, status)
      return Again.new(error) if ok || [502, 503, 504].include?(status)

      raise error
    end

    # A read changed nothing. A change may have been made before its answer
    # was lost.
    def no_answer(why, key, status = nil)
      after = "Try again in a moment."
      if key
        after = "The change may or may not have been made. Send it again with idempotency key #{key} to find out. " \
                "It is never made twice."
      end
      Error.new("#{why} #{after}", code: "no_answer", status: status, idempotency_key: key)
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
