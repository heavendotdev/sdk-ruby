# frozen_string_literal: true

require "ipaddr"
require "json"
require "net/http"
require "securerandom"
require "time"
require "pathname"
require "uri"

module Heaven
  # A client for running commands in Heaven sandboxes. Use #sandboxes with a CLI sign-in or project key to
  # run commands, retrieve job results and transfer files.
  #
  # The Computer API (#computers, #operations, #exec and #command) and
  # the following retry rules apply to legacy pools.
  #
  # Retries follow docs/API.md, "Retries":
  #
  # - A read, or a change sent with a request ID, is sent again after a
  #   lost connection, a timeout, an answer that isn't Heaven's (a proxy's
  #   429 or 5xx, or one cut short), or Heaven's busy, rate_limited,
  #   unavailable or unknown. A change carries the same Idempotency-Key
  #   every time, so a repeat answers the first attempt and never makes a
  #   second Computer, operation or purchase.
  # - Any other change, exec included, is sent again only when the
  #   connection was never made, or after Heaven's own busy, rate_limited
  #   or unavailable, which say nothing changed. A lost answer raises
  #   UnknownOutcomeError: check before repeating it.
  class Client
    DEFAULT_DOMAIN = "heaven.dev"

    # exec's stdin in JSON is at most 1 MiB; more is sent as the body.
    EXEC_JSON_STDIN_LIMIT = 1 << 20

    # The longest wait one operation view takes.
    OPERATION_WAIT_LIMIT = 600

    # Retry modes: :idempotent for reads and changes sent with a request
    # ID, :once for everything else.
    RETRY_MODES = %i[idempotent once].freeze

    # Kinds that say nothing changed, so any request may be sent again.
    NOTHING_CHANGED = %w[busy rate_limited unavailable].freeze

    # A request ID: 1 to 128 visible ASCII characters (the lobby takes 1 to
    # 128 bytes; a header value cannot carry the rest unchanged).
    REQUEST_ID = /\A[\x21-\x7e]{1,128}\z/

    # HTTP status to kind, for an answer that is not Heaven's JSON.
    STATUS_KINDS = {
      400 => "invalid", 401 => "unauthenticated", 402 => "payment_required", 403 => "denied",
      404 => "not_found", 409 => "conflict", 429 => "busy", 502 => "unavailable",
      503 => "unavailable", 504 => "unavailable"
    }.freeze

    # A sandbox's files, whose download answers raw bytes and whose
    # transfers get the longer file timeout.
    SANDBOX_FILES = %r{\A/v1/sandboxes/[A-Za-z0-9_-]{1,64}/files\z}

    # The project API's routes, which answer plain JSON, not Heaven's
    # envelope.
    PROJECT_ROUTES = %r{\A/v1/(?:sandboxes|sandbox-tickets|snapshots)(?:/|\z)|\A/v1/project/(?:wallet)?\z}
    private_constant :SANDBOX_FILES, :PROJECT_ROUTES

    attr_reader :base_url, :timeout, :open_timeout, :max_retries, :max_retry_wait, :computers, :operations, :sandboxes

    # [api_key] the bearer credential: a project key, an API key, a CLI
    #           sign-in's key or a signed heaven0 token. Defaults to
    #           HEAVEN_API_KEY. Without a key or an explicit address,
    #           sandbox requests use the project saved by hvn auth login.
    # [domain] the deployment, as the heaven program's HEAVEN_DOMAIN:
    #          heaven.dev by default.
    # [base_url] the origin to send to, overriding +domain+. http:// is
    #            accepted only for a loopback address (tests).
    # [timeout] seconds to wait for each answer. Defaults to 90 for sandbox files, otherwise 60.
    # [open_timeout] seconds to connect, TLS included.
    # [max_retries] how many more times a request may be sent (see above);
    #               0 sends each once.
    # [max_retry_wait] the longest retry_after to wait out; a longer one
    #                  is raised at once.
    def initialize(api_key: nil, domain: nil, base_url: nil, timeout: nil, open_timeout: 10,
                   max_retries: 2, max_retry_wait: 30)
      key = api_key || ENV["HEAVEN_API_KEY"]
      if key.nil? && domain.nil? && base_url.nil?
        base_url, @login_token, @project = project_login
      elsif key.to_s.empty?
        raise ArgumentError, "No credential: pass api_key: or set HEAVEN_API_KEY."
      end

      base_url ||= "https://#{domain || ENV.fetch('HEAVEN_DOMAIN', nil) || DEFAULT_DOMAIN}"
      @origin = checked_origin(base_url)
      @base_url = @origin.to_s.chomp("/")
      @api_key = key
      @timeout = timeout || 60
      @file_timeout = timeout || 90
      @open_timeout = open_timeout
      @max_retries = max_retries
      @max_retry_wait = max_retry_wait
      @sleeper = ->(seconds) { sleep(seconds) }
      @catalog = nil
      @catalog_lock = Mutex.new
      @sandboxes = Sandboxes.new(self)
      @computers = Computers.new(self)
      @operations = Operations.new(self)
    end

    # The key never appears.
    def inspect = "#<#{self.class.name} base_url=#{@base_url.inspect}>"
    alias to_s inspect

    # A fresh request ID. Choose one before the first attempt of a change
    # and pass it to every attempt of that change.
    def self.new_request_id = SecureRandom.uuid

    # Runs one shell command in a Computer, as `ssh NAME CMD` does, and
    # answers its combined output and exit status as an ExecResult.
    #
    # The command has 30 seconds and 1 MiB of output. +stdin+ (a String
    # of bytes) up to 1 MiB goes in the JSON body; more is the request
    # body. A command that exits non-zero is its answer, not an error. A
    # command is never sent again once it may have started: a lost answer
    # raises UnknownOutcomeError, and whether it ran is checked inside the
    # Computer.
    def exec(computer, command, stdin: nil, timeout: nil)
      raise ArgumentError, "command is one shell command line, a String." unless command.is_a?(String)

      r = if stdin && stdin.bytesize > EXEC_JSON_STDIN_LIMIT
            request(:post, "/v1/computer/exec", query: { computer: computer, command: command },
                                                 content: stdin.b, retry_mode: :once, timeout: timeout)
          else
            body = { computer: computer, command: command }
            body[:stdin] = [stdin.b].pack("m0") if stdin
            request(:post, "/v1/computer/exec", body: body, retry_mode: :once, timeout: timeout)
          end
      ExecResult.from_json(r.data || {})
    end

    # Sends any command in the catalog by its name or alias ("pool
    # rename"), with its fields as the command reference names them
    # (<tt>{pool: "web", name: "www"}</tt>), and answers a Response.
    #
    # A command that takes a request ID (a request-id flag in the catalog)
    # always carries one as its Idempotency-Key: +request_id+, or a new one,
    # which the answer and any error carry. +request_id+ for a command
    # that takes none raises ArgumentError before anything is sent.
    def command(name, fields = {}, request_id: nil, timeout: nil)
      entry = catalog[name.to_s]
      raise ArgumentError, "No command #{name.inspect} in the catalog: see GET /v1/command/." unless entry

      route = entry["route"]
      raise ArgumentError, "`#{entry['name']}` has no HTTPS endpoint; it runs over SSH only." unless route

      takes_id = Client.takes_request_id?(entry)
      raise ArgumentError, "`#{entry['name']}` takes no request ID (docs/API.md, Retries)." if request_id && !takes_id

      sent = fields.to_h.transform_keys(&:to_s)
      raise ArgumentError, "Pass request_id: as a keyword, not a field." if sent.key?("request_id")

      sent["view"] = route["view"] if route["view"]
      sent["action"] = route["action"] if route["action"]
      if route["method"] == "GET"
        request(:get, route["path"], query: sent, timeout: timeout)
      else
        request(:post, route["path"], body: sent, request_id: takes_id ? request_id || Client.new_request_id : nil,
                                       timeout: timeout)
      end
    end

    # The catalog by command name and alias, read once from GET
    # /v1/command/, as the heaven program reads it.
    def catalog
      @catalog_lock.synchronize do
        @catalog ||= begin
          commands = (request(:get, "/v1/command/").data || {})["commands"] || []
          raise UnavailableError, "Heaven listed no commands." if commands.empty?

          by_name = {}
          commands.each { |c| (c["aliases"] || []).each { by_name[_1] ||= c } }
          commands.each { |c| by_name[c["name"]] = c }
          by_name.freeze
        end
      end
    end

    # Whether a catalog entry takes a request ID, as the heaven program
    # decides it: a request-id flag.
    def self.takes_request_id?(entry)
      (entry["flags"] || []).any? { _1["name"] == "request-id" }
    end

    # Sends one request to this client's origin and answers a Response,
    # raising a Heaven::Error for a refusal. Every method above goes
    # through it.
    #
    # +method+ is GET, POST or DELETE (a change, sent without a body).
    # +path+ is an absolute path on the origin (/v1/...). +query+ is
    # encoded as the API reads it (an Array repeats its field, true and
    # false are switches); +body+ is sent as JSON, or +content+ as
    # application/octet-stream. +request_id+ is the Idempotency-Key.
    #
    # +retry_mode+ is :idempotent for a GET or a request with a +request_id+,
    # and :once for any other. :idempotent for a change without a
    # +request_id+ raises ArgumentError. +retry_unknown+ false raises
    # Heaven's +unknown+ at once instead of sending it again, for a caller
    # that reconciles it itself (Operations#wait). Redirects are never
    # followed.
    def request(method, path, query: nil, body: nil, content: nil, request_id: nil, retry_mode: nil, timeout: nil,
                retry_unknown: true)
      method = method.to_s.upcase
      raise ArgumentError, "method is GET, POST or DELETE, not #{method}." unless %w[GET POST DELETE].include?(method)
      if request_id && !REQUEST_ID.match?(request_id.to_s)
        raise ArgumentError, "A request ID is 1 to 128 visible ASCII characters, such as a UUID."
      end

      change = method != "GET"
      timeout ||= @file_timeout if SANDBOX_FILES.match?(path.to_s)
      mode = retry_mode || (!change || request_id ? :idempotent : :once)
      raise ArgumentError, "retry_mode is :idempotent or :once, not #{mode.inspect}." unless RETRY_MODES.include?(mode)
      if mode == :idempotent && change && request_id.nil?
        raise ArgumentError, "Only a change sent with a request_id may be repeated after a lost answer."
      end
      raise ArgumentError, "Send body: or content:, not both." if body && content
      raise ArgumentError, "A DELETE carries no body." if method == "DELETE" && (body || content)

      path = checked_path(path)
      headers = default_headers
      if @login_token
        unless PROJECT_ROUTES.match?(path) && !path.include?("%")
          raise ArgumentError, "Use an API key for calls outside the signed-in project."
        end
        query = query.to_h.transform_keys(&:to_s)
        if query.key?("project") && query["project"] != @project
          raise ArgumentError, "Choose the project with hvn project use."
        end
        query["project"] = @project
        headers["Authorization"] = "Bearer #{@login_token}"
      end
      target = "#{path}#{query && !query.empty? ? "?#{encode_query(query)}" : ''}"
      payload = nil
      if body
        payload = JSON.generate(body)
        headers["Content-Type"] = "application/json"
      elsif content
        payload = content
        headers["Content-Type"] = "application/octet-stream"
      end
      headers["Idempotency-Key"] = request_id if request_id

      attempt = 0
      loop do
        err = begin
          return send_once(method, target, payload, headers, timeout || @timeout)
        rescue NotSent => e
          UnavailableError.new("Could not connect to #{@base_url}: #{e.message}. Nothing was sent.")
        rescue Lost => e
          if change
            UnknownOutcomeError.new(lost_message(e.message, request_id), request_id: request_id,
                                                                          retry_after: e.retry_after)
          else
            UnavailableError.new("#{e.message} A read changes nothing; send it again.", retry_after: e.retry_after)
          end
        rescue Error => e
          e
        end
        err.request_id = request_id if change && err.request_id.nil? && request_id
        retryable = if mode == :idempotent
                      NOTHING_CHANGED.include?(err.kind) || (retry_unknown && err.kind == "unknown")
                    else
                      # Only Heaven's own word that nothing changed: a
                      # proxy's 429 or 503 cannot say whether the lobby
                      # acted.
                      NOTHING_CHANGED.include?(err.kind) && !err.not_heavens
                    end
        raise err if !retryable || attempt >= @max_retries

        wait = err.retry_after || [0.5 * (2**attempt), 8.0].min
        raise err if wait > @max_retry_wait

        @sleeper.call(wait)
        attempt += 1
      end
    end

    # The connection never reached Heaven.
    class NotSent < StandardError; end # :nodoc:

    # The request may have reached Heaven, but its answer was lost or
    # can't be read as Heaven's.
    class Lost < StandardError # :nodoc:
      attr_reader :retry_after

      def initialize(message, retry_after: nil)
        @retry_after = retry_after
        super(message)
      end
    end

    private

    # What a connection that broke after it was made raises.
    CONNECTION_ERRORS = [SystemCallError, IOError, EOFError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse,
                         Zlib::Error].freeze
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

    def default_headers
      {
        "Authorization" => "Bearer #{@api_key}",
        "Accept" => "application/json",
        "User-Agent" => "heaven-ruby/#{VERSION} ruby/#{RUBY_VERSION}"
      }
    end

    # A connection to the origin, started. NotSent when it could not be
    # made, so nothing reached Heaven.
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
      begin
        http.start
      rescue Net::OpenTimeout, SystemCallError, SocketError, OpenSSL::SSL::SSLError, IOError => e
        raise NotSent, e.message
      end
      http
    end

    def send_once(method, target, payload, headers, read_timeout)
      http = connect(read_timeout)
      begin
        req = case method
              when "GET" then Net::HTTP::Get.new(target, headers)
              when "DELETE" then Net::HTTP::Delete.new(target, headers)
              else Net::HTTP::Post.new(target, headers)
              end
        req.body = payload if payload
        res = http.request(req)
        raw = res.body || ""
      rescue Net::ReadTimeout, Net::WriteTimeout => e
        raise Lost, "No answer within #{read_timeout} seconds (#{e.class.name})."
      rescue *CONNECTION_ERRORS => e
        raise Lost, "The connection failed: #{e.message}."
      ensure
        http.finish if http.started?
      end
      answer(method, target, res, raw)
    end

    def answer(method, target, res, raw)
      status = res.code.to_i
      heaven_id = res["Heaven-Request-Id"]
      header_wait = res["Retry-After"]&.strip&.then { _1.match?(/\A\d+\z/) ? _1.to_i : nil }
      where = "#{@base_url}#{target.split('?').first}"
      if (300..399).cover?(status)
        # Never followed: a redirect would carry the credential, or a
        # change's body, somewhere this client was not pointed at.
        raise RedirectError.new(
          "HTTP #{status} from #{where}: a redirect to #{(res['Location'] || 'nowhere').inspect}, not followed. " \
          "Point base_url at the deployment's own origin.", status: status, heaven_request_id: heaven_id
        )
      end
      path = target.split("?").first
      envelope = begin
        if method == "GET" && SANDBOX_FILES.match?(path) && status == 200
          { "version" => 1, "data" => raw.b }
        else
          data = raw.empty? ? nil : JSON.parse(raw)
          if PROJECT_ROUTES.match?(path) && data.is_a?(Hash)
            if [200, 202].include?(status)
              { "version" => 1, "data" => data }
            elsif data["error"].is_a?(String)
              { "error" => { "kind" => data["code"], "message" => data["error"] } }
            else
              data
            end
          else
            data
          end
        end
      rescue JSON::ParserError
        nil
      end
      if envelope.is_a?(Hash) && envelope["error"].is_a?(Hash)
        err = Error.from_body(envelope["error"], status: status, heaven_request_id: heaven_id)
        err.retry_after = header_wait if err.retry_after.nil?
        raise err
      end
      unless (200..299).cover?(status) && envelope.is_a?(Hash) && envelope["version"] == 1
        # Not Heaven's answer: a proxy's page, or one garbled. A read may
        # be sent again; a change's outcome is unknown unless the status
        # says it was refused outright.
        message = "HTTP #{status} from #{where} without Heaven's answer."
        kind = STATUS_KINDS[status] || (method == "GET" ? "unavailable" : nil)
        raise Lost.new(message, retry_after: header_wait) if method != "GET" && (kind.nil? || status == 429 || status >= 500)

        err = (KINDS[kind] || Error).new(message, kind: kind, status: status, retry_after: header_wait,
                                                  heaven_request_id: heaven_id)
        err.not_heavens = true
        raise err
      end
      exit_status = res["Heaven-Exit-Status"]
      Response.new(data: envelope["data"], status: status, headers: res.to_hash.transform_values { _1.join(", ") },
                   heaven_request_id: heaven_id,
                   exit_status: exit_status&.match?(/\A\d+\z/) ? exit_status.to_i : nil)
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

    # A path on the client's own origin: absolute, with no host, query,
    # fragment or dot segment of its own.
    def checked_path(path)
      path = path.to_s
      if !path.start_with?("/") || path.start_with?("//") || path.match?(/[?#\\@\x00-\x20\x7f]/) ||
         path.split("/").any? { %w[. ..].include?(_1) }
        raise ArgumentError, "#{path.inspect} is not a path on the origin, such as /v1/computer/."
      end
      path
    end

    def encode_query(query)
      pairs = query.flat_map do |name, value|
        Array(value).map do |v|
          case v
          when true, false, String, Integer, Float, Symbol then [name.to_s, v.to_s]
          else raise ArgumentError, "Query field #{name} cannot be #{v.class}; a GET takes strings, numbers, " \
                                    "booleans and arrays of them."
          end
        end
      end
      URI.encode_www_form(pairs)
    end

    def lost_message(reason, request_id)
      if request_id
        "#{reason} The outcome is unknown: send the same request again with request_id: #{request_id.inspect}."
      else
        "#{reason} The outcome is unknown: check before repeating it (docs/API.md, Retries)."
      end
    end
  end

  # Computers: <tt>client.computers</tt>.
  class Computers
    def initialize(client)
      @client = client
    end

    # The Computers you may see, narrowed by the filters. With +limit+,
    # one page by name, whose +next+ is the next page's +after+; without
    # it, every match.
    def list(pool: nil, tag: nil, pattern: nil, states: nil, shared: nil, organization: nil, limit: nil, after: nil)
      query = { pool: pool, tag: tag, pattern: pattern, states: states && Array(states), shared: shared,
                organization: organization, limit: limit, after: after }.compact
      ComputerPage.from_json(@client.request(:get, "/v1/computer/", query: query).data || {})
    end

    # Each matching Computer, read +page_size+ at a time. Without a block,
    # an Enumerator.
    def each(page_size: 100, **filters)
      return enum_for(:each, page_size: page_size, **filters) unless block_given?

      after = nil
      loop do
        page = list(limit: page_size, after: after, **filters)
        page.computers.each { yield _1 }
        break unless page.next

        after = page.next
      end
    end

    # One Computer by name or ID, with its latest operations, as
    # ComputerDetails. Raises NotFoundError when there is none you may
    # reach.
    def get(computer, organization: nil)
      query = { computer: computer, organization: organization }.compact
      ComputerDetails.from_json(@client.request(:get, "/v1/computer/", query: query).data || {})
    end

    # Creates one Computer and answers Accepted: its operation, its
    # request ID and where to reach it.
    #
    # +fields+ are the rest of create's fields as the command reference
    # names them (template:, image:, disk:, tags:, setup_script:,
    # copy: {computer: ...}, ...). Without a pool it uses your default
    # pool. It always carries a request ID: +request_id+, or a new one
    # (in the answer and any error), so sending it again after a lost
    # answer never makes a second Computer. For count:, names: or
    # dry_run:, whose answers list several, use client.command("create").
    def create(name = nil, pool: nil, request_id: nil, **fields)
      several = %i[count names dry_run] & fields.keys.map(&:to_sym)
      unless several.empty?
        raise ArgumentError, "create makes one Computer; send #{several.join(', ')} with client.command(\"create\", ...)."
      end

      body = fields.merge({ name: name, pool: pool }.compact)
      r = @client.request(:post, "/v1/computer/create", body: body,
                                                        request_id: request_id || Client.new_request_id)
      Accepted.from_json(r.data || {})
    end

    # Creates one Computer and waits up to +timeout+ seconds for it to be
    # made. Answers the Accepted create and its finished Operation.
    # Raises OperationFailedError when it failed or was superseded, and
    # WaitTimeoutError when it is still being made at the deadline (it
    # goes on; wait for the error's +operation+ again).
    def create_and_wait(name = nil, timeout: Client::OPERATION_WAIT_LIMIT, **fields)
      accepted = create(name, **fields)
      op = @client.operations.wait(accepted.operation, timeout: timeout)
      unless op.done?
        raise WaitTimeoutError.new("#{accepted.name} was still being created after #{timeout} seconds.",
                                   operation: op, request_id: accepted.request_id)
      end
      unless op.complete?
        raise OperationFailedError.new("Creating #{accepted.name} #{op.state}: #{op.message || 'no reason given'}",
                                       operation: op, request_id: accepted.request_id)
      end
      [accepted, op]
    end

    # Deletes Computers, by name or ID, with their disks and snapshots, at
    # once and without confirmation. Answers a DeleteResult with one
    # Removal per Computer; a refusal of some is in their +error+, not
    # raised.
    def delete(*computers, request_id: nil)
      computers = computers.flatten
      raise ArgumentError, "Name at least one Computer to delete." if computers.empty?

      r = @client.request(:post, "/v1/computer/delete", body: { computers: computers },
                                                        request_id: request_id || Client.new_request_id)
      DeleteResult.from_json(r.data || {})
    end
  end

  # Operations: <tt>client.operations</tt>.
  class Operations
    def initialize(client)
      @client = client
    end

    # An operation or operation group as it is now: an Operation or an
    # OperationGroup.
    def get(operation)
      r = @client.request(:get, "/v1/operation/", query: { operation: id_of(operation) })
      Heaven.operation_from_view(r.data || {})
    end

    # Waits up to +timeout+ seconds for an operation (its ID, or an
    # Operation, Accepted or OperationGroup) to finish and answers it as it
    # is then. One still accepted at the deadline is answered as it is, not
    # raised: the work goes on, and waiting again picks it up. Each request
    # waits at most 10 minutes on Heaven's side.
    #
    # When Heaven's wait ends before the operation does, it answers 503
    # +unknown+ (naming the operation as +operation_id+, or for a group
    # naming none): the wait ended, not the work. After that answer, from
    # Heaven itself and naming no other operation, wait reads the operation
    # once by ID, without waiting,
    # and answers that, or waits again when +timeout+ is longer than the
    # 10 minutes one request waits. Any other
    # refusal, and an answer lost or not Heaven's, is raised as it is: it
    # never guesses an outcome, and reading never repeats the change.
    def wait(operation, timeout: Client::OPERATION_WAIT_LIMIT)
      id = id_of(operation)
      deadline = monotonic + timeout
      loop do
        remaining = deadline - monotonic
        left = remaining.ceil.clamp(1, Client::OPERATION_WAIT_LIMIT)
        op = begin
          r = @client.request(:get, "/v1/operation/", query: { operation: id, wait: true, timeout: "#{left}s" },
                                                      timeout: left + 30, retry_unknown: false)
          Heaven.operation_from_view(r.data || {})
        rescue UnknownOutcomeError => e
          raise unless e.status == 503 && [nil, id].include?(e.operation_id)

          op = get(id)
          # Heaven waited the time asked: answer what the read says, unless
          # the caller's timeout is past one request's limit.
          return op if op.done? || remaining <= Client::OPERATION_WAIT_LIMIT

          op
        end
        return op if op.done? || monotonic >= deadline
      end
    end

    private

    def id_of(operation)
      case operation
      when String then operation
      when Accepted then operation.operation.id
      when Operation, OperationGroup then operation.id
      else raise ArgumentError, "An operation is its ID, an Operation, an OperationGroup or an Accepted."
      end
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
