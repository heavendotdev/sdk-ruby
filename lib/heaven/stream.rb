# frozen_string_literal: true

module Heaven
  # A streamed command began, but its exit status never arrived: whether
  # it finished is unknown, and it is never run again for you. Check the
  # Computer before running it again. #from_heaven? is true when the lobby
  # ended the stream with its own error line (the message is its own), and
  # false when the stream was cut, unreadable or past its timeout.
  class ExecStreamError < UnknownOutcomeError
    def initialize(message, from_heaven:, **kw)
      @from_heaven = from_heaven
      super(message, status: 200, **kw)
    end

    def from_heaven? = @from_heaven
  end

  # A command's output as it is written: /v1/computer/exec with
  # Accept: application/x-ndjson (docs/API.md, "Running commands in a
  # Computer") answers one JSON line per piece of output,
  # {"stdout":BASE64} or {"stderr":BASE64}, then {"exit_code":N}, or
  # {"error":MESSAGE} when no exit status arrived.
  class Client
    # How long a streamed command is waited for, in seconds, from sending
    # it to its exit status: the lobby stops one after an hour, and the
    # minute more lets its last line arrive.
    STREAM_TIMEOUT = 3660

    # The longest line read; the lobby's are at most about 44 KiB.
    MAX_STREAM_LINE = 16 << 20

    # Runs one shell command in a Computer and gives its output as it is
    # written, standard output and standard error apart, for up to the
    # lobby's hour. Answers its exit status, an Integer, non-zero included.
    #
    #   status = client.exec_stream("blog", "make test") do |stream, data|
    #     (stream == :stderr ? $stderr : $stdout).write(data)
    #   end
    #
    # The block gets +:stdout+ or +:stderr+ and the bytes as written (a
    # binary String, not necessarily whole lines). Without a block they
    # are written to +out+ and +err+ (any object with +write+; $stdout and
    # $stderr unless given, nil to drop), as +system+ does.
    #
    # A refusal before the command starts raises its Error as #exec does.
    # Once the stream has begun, one that ends without an exit status
    # raises ExecStreamError. It is sent once and never again. +break+ or
    # an exception in the block ends the request, which stops the command.
    # +timeout+ bounds the whole stream, apart from the client's +timeout+.
    def exec_stream(computer, command, stdin: nil, out: $stdout, err: $stderr, timeout: STREAM_TIMEOUT, &block)
      raise ArgumentError, "command is one shell command line, a String." unless command.is_a?(String)

      block ||= lambda do |stream, data|
        io = stream == :stderr ? err : out
        next unless io

        io.write(data)
        io.flush if io.respond_to?(:flush)
      end
      target, payload, type = exec_payload(computer, command, stdin)
      headers = default_headers.merge("Accept" => "application/x-ndjson", "Content-Type" => type)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      begin
        http = connect(timeout)
      rescue NotSent => e
        raise UnavailableError, "Could not connect to #{@base_url}: #{e.message}. Nothing was sent."
      end
      heaven_id = nil
      began = false
      block_failed = nil
      begin
        req = Net::HTTP::Post.new(target, headers)
        req.body = payload
        http.request(req) do |res|
          heaven_id = res["Heaven-Request-Id"]
          unless res.code == "200" && res["Content-Type"].to_s.split(";").first.to_s.strip.casecmp?("application/x-ndjson")
            answer("POST", target, res, res.body || "")
            raise Lost, "HTTP #{res.code} from #{@base_url} without a stream."
          end
          began = true
          pending = String.new(encoding: Encoding::BINARY)
          res.read_body do |chunk|
            pending << chunk.b
            while (i = pending.index("\n"))
              item = stream_line(pending.slice!(0, i + 1), heaven_id)
              return item if item.is_a?(Integer)
              next unless item

              begin
                block.call(*item)
              rescue Exception => e # rubocop:disable Lint/RescueException
                block_failed = e
                raise
              end
            end
            raise stream_lost("A line of the stream was too long to read.", heaven_id) if pending.bytesize > MAX_STREAM_LINE

            left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            raise stream_lost("No exit status within the stream's timeout (#{timeout} s).", heaven_id) if left <= 0

            http.read_timeout = left
          end
          what = pending.empty? ? "The stream ended without the command's exit status." : "The stream ended in the middle of a line."
          raise stream_lost(what, heaven_id)
        end
      rescue Net::ReadTimeout, Net::WriteTimeout => e
        raise block_failed if block_failed
        raise stream_lost("No exit status within the stream's timeout (#{timeout} s).", heaven_id) if began

        raise may_have_run("No answer within #{timeout} seconds (#{e.class.name}).", heaven_id)
      rescue *CONNECTION_ERRORS => e
        raise block_failed if block_failed
        raise stream_lost("The stream was cut: #{e.message}.", heaven_id) if began

        raise may_have_run("The connection failed: #{e.message}.", heaven_id)
      rescue Lost => e
        raise may_have_run(e.message, heaven_id)
      ensure
        # Before the exit status (a break, an error) this ends the request,
        # which stops the command.
        http.finish if http.started?
      end
    end

    private

    # exec's request: up to 1 MiB of input in the JSON body, more as the
    # request body with the fields in the query.
    def exec_payload(computer, command, stdin)
      if stdin && stdin.bytesize > EXEC_JSON_STDIN_LIMIT
        query = encode_query(computer: computer.to_s, command: command)
        ["/v1/computer/exec?#{query}", stdin.b, "application/octet-stream"]
      else
        body = { computer: computer, command: command }
        body[:stdin] = [stdin.b].pack("m0") if stdin
        ["/v1/computer/exec", JSON.generate(body), "application/json"]
      end
    end

    # A line of the stream: [stream, bytes], an exit status, or nil to skip.
    # Raises ExecStreamError for the lobby's error line or a line that
    # cannot be read.
    def stream_line(line, heaven_id)
      text = line.force_encoding(Encoding::UTF_8).strip
      return nil if text.empty?

      item = begin
        JSON.parse(text)
      rescue JSON::ParserError, EncodingError
        nil
      end
      raise stream_lost("A line of the stream could not be read.", heaven_id) unless item.is_a?(Hash)

      %w[stdout stderr].each do |name|
        next unless item.key?(name)

        data = item[name]
        unless data.is_a?(String) && data.match?(%r{\A[A-Za-z0-9+/]*={0,2}\z}) && (data.length % 4).zero?
          raise stream_lost("A line of the stream could not be read.", heaven_id)
        end

        return [name.to_sym, data.unpack1("m0")]
      end
      return item["exit_code"] if item["exit_code"].is_a?(Integer)
      raise ExecStreamError.new(item["error"], from_heaven: true, heaven_request_id: heaven_id) if item["error"].is_a?(String)

      nil # a line this SDK does not know yet
    end

    def stream_lost(reason, heaven_id)
      ExecStreamError.new("#{reason} Whether the command finished is unknown: check the Computer before running it again.",
                          from_heaven: false, heaven_request_id: heaven_id)
    end

    def may_have_run(reason, heaven_id)
      UnknownOutcomeError.new("#{reason} The command may have run: check inside the Computer before running it again.",
                              heaven_request_id: heaven_id)
    end
  end
end
