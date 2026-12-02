# frozen_string_literal: true

require "securerandom"
require "stringio"

module Heaven
  # An upload's answer (UploadResult): the file's +path+ in the Computer
  # and the +bytes+ it now holds.
  Upload = Data.define(:path, :bytes, :raw) do
    def self.from_json(d) = new(path: d["path"], bytes: d["bytes"], raw: d)
  end

  # A download cut short after +bytes+ arrived. Reading changes nothing in
  # the Computer, so it can be sent again; a file download_file was
  # writing is left as it was, and an IO passed to download has the
  # +bytes+ that arrived.
  class DownloadCutError < UnavailableError
    attr_reader :bytes

    def initialize(message, bytes:, **kw)
      @bytes = bytes
      super(message, **kw)
    end
  end

  # Files in a Computer, through /v1/computer/exec as `scp` moves them
  # (docs/API.md, "Running commands in a Computer"). Each streams, so a
  # file of any size takes the same memory. They need the `exec` command
  # and, like a command, a running Computer.
  class Client
    # Replaces the file at +path+ in +computer+ with +source+: a String of
    # bytes, or an IO (or anything with +read+) read to its end. Answers an
    # Upload. Heaven writes beside the old file and renames over it once
    # the bytes are whole, so a refused or broken upload leaves the old
    # file as it was. +mode+ (0o644 or "0644") sets its permissions; without
    # it an existing file keeps its own.
    #
    # Repeating an upload is harmless, so one that broke is sent again when
    # its source can be read again: a String, or an IO that can seek back
    # to where it started (a File, a StringIO). A pipe or socket is read
    # once: when the answer is lost after it was sent whole the outcome is
    # unknown (UnknownOutcomeError: read the file to see), and when it broke
    # before then the file is unchanged (UnavailableError).
    def upload(computer, path, source, mode: nil)
      unless source.is_a?(String) || source.respond_to?(:read)
        raise ArgumentError, "An upload's source is a String of bytes or an IO; for a local file use upload_file."
      end

      send_upload(computer, path, mode, Source.new(source))
    end

    # Replaces the file at +path+ in +computer+ with the local file at
    # +local_path+, read as it is sent. Answers an Upload, as #upload.
    def upload_file(computer, local_path, path, mode: nil)
      File.open(local_path, "rb") { |f| upload(computer, path, f, mode: mode) }
    end

    # Writes the file at +path+ in +computer+ to +to+ (an IO, or anything
    # with +write+) as it arrives, and answers how many bytes it wrote. A
    # missing or unreadable file is refused before any byte. A download cut
    # short raises DownloadCutError: +to+ then holds the bytes that arrived
    # (its +bytes+), and a whole copy needs a fresh destination. It is sent
    # again by itself only while nothing has been written.
    def download(computer, path, to)
      raise ArgumentError, "A download's destination is an IO, or anything with write." unless to.respond_to?(:write)

      receive_download(computer, path, restart: nil) { |chunk| to.write(chunk) }
    end

    # Writes the file at +path+ in +computer+ to +local_path+ and answers
    # how many bytes it wrote. It writes beside +local_path+ and renames
    # over it only once the file is whole, so a refusal or a download cut
    # short (DownloadCutError) leaves a file already there as it was. A
    # replaced file keeps its permissions; a new one gets the umask's.
    def download_file(computer, path, local_path)
      local_path = local_path.to_s
      dir = File.dirname(local_path)
      part = File.join(dir, ".#{File.basename(local_path)}.#{SecureRandom.hex(6)}.part")
      placed = false
      File.open(part, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o600) do |f|
        bytes = receive_download(computer, path, restart: -> { f.truncate(0) && f.rewind }) { |chunk| f.write(chunk) }
        f.flush
        f.fsync
        mode = File.exist?(local_path) ? File.stat(local_path).mode & 0o7777 : 0o666 & ~File.umask
        f.chmod(mode)
        File.rename(part, local_path)
        placed = true
        bytes
      end
    ensure
      File.unlink(part) if part && !placed && File.exist?(part)
    end

    # An upload's source, read as the request is sent: it counts what it
    # gave and whether it reached the end, and keeps a failure of its own
    # apart from the connection's. It can be read again when it is a
    # String or an IO that seeks back.
    class Source # :nodoc:
      attr_reader :sent, :failed

      def initialize(source)
        @io = source.is_a?(String) ? StringIO.new(source.b) : source
        @start = begin
          @io.pos if @io.respond_to?(:pos) && @io.respond_to?(:seek)
        rescue SystemCallError, IOError
          nil # a pipe or a socket
        end
        @sent = 0
        @eof = false
        @failed = nil
      end

      def replayable? = !@start.nil?

      # Whether every byte was handed on.
      def whole? = @eof

      def rewind!
        @io.seek(@start)
        @sent = 0
        @eof = false
      end

      # IO.copy_stream reads it so, a chunk at a time.
      def read(length = nil, buffer = nil)
        chunk = @io.read(length || 64 << 10)
        if chunk.nil? || chunk.empty?
          @eof = true
          buffer&.clear
          return nil
        end
        @sent += chunk.bytesize
        buffer ? buffer.replace(chunk.b) : chunk.b
      rescue StandardError => e
        @failed = e
        raise
      end
    end

    private

    # How long an upload waits for Heaven's 100 Continue before it sends
    # its bytes anyway (a proxy may never send one).
    CONTINUE_TIMEOUT = 2
    private_constant :CONTINUE_TIMEOUT

    def send_upload(computer, path, mode, source)
      query = { computer: computer.to_s, upload: remote_path(path) }
      query[:mode] = file_mode(mode) unless mode.nil?
      target = "/v1/computer/exec?#{encode_query(query)}"
      # Expect: 100-continue lets Heaven refuse (a wrong name, path or
      # access) before any byte is sent, where it answers that.
      headers = default_headers.merge("Content-Type" => "application/octet-stream",
                                      "Transfer-Encoding" => "chunked", "Expect" => "100-continue")
      attempt = 0
      loop do
        source.rewind! if attempt.positive? && source.replayable?
        not_sent = false
        err = begin
          return Upload.from_json(post_stream(target, headers, source).data || {})
        rescue NotSent => e
          not_sent = true
          UnavailableError.new("Could not connect to #{@base_url}: #{e.message}. Nothing was sent.")
        rescue Lost => e
          raise source.failed if source.failed
          if source.whole?
            UnknownOutcomeError.new("#{e.message} The upload to #{path} on #{computer} was sent whole, so whether " \
                                    "the file was replaced is unknown: read it to see, or send it again.",
                                    retry_after: e.retry_after)
          else
            UnavailableError.new("#{e.message} The upload to #{path} on #{computer} was cut short after " \
                                 "#{source.sent} bytes, so the file is unchanged.", retry_after: e.retry_after)
          end
        rescue Error => e
          e
        end
        raise source.failed if source.failed
        # Sent again only from the start of a source that has one, after
        # what leaves the old file or replaces it with the same bytes.
        retryable = not_sent || source.sent.zero? && !source.whole? && NOTHING_CHANGED.include?(err.kind) ||
                    source.replayable? && (NOTHING_CHANGED.include?(err.kind) || err.kind == "unknown")
        raise err if !retryable || attempt >= @max_retries

        wait = err.retry_after || [0.5 * (2**attempt), 8.0].min
        raise err if wait > @max_retry_wait

        @sleeper.call(wait)
        attempt += 1
      end
    end

    def post_stream(target, headers, source)
      http = connect(@timeout)
      http.continue_timeout = CONTINUE_TIMEOUT
      begin
        req = Net::HTTP::Post.new(target, headers)
        req.body_stream = source
        res = http.request(req)
        raw = res.body || ""
      rescue Net::ReadTimeout, Net::WriteTimeout => e
        raise Lost, "No answer within #{@timeout} seconds (#{e.class.name})."
      rescue *CONNECTION_ERRORS => e
        raise Lost, "The connection failed: #{e.message}."
      ensure
        http.finish if http.started?
      end
      answer("POST", target, res, raw)
    end

    # Streams a download to the block and answers its bytes. +restart+
    # empties the destination, so a download cut short may start over; nil
    # sends it again only while nothing was written.
    def receive_download(computer, path, restart:, &sink)
      target = "/v1/computer/exec?#{encode_query(computer: computer.to_s, download: remote_path(path))}"
      attempt = 0
      loop do
        written = 0
        err = begin
          return get_stream(target) do |chunk|
            sink.call(chunk)
            written += chunk.bytesize
          end
        rescue NotSent => e
          UnavailableError.new("Could not connect to #{@base_url}: #{e.message}. Nothing was sent.")
        rescue Lost => e
          if written.zero?
            UnavailableError.new("#{e.message} A download changes nothing; send it again.", retry_after: e.retry_after)
          else
            DownloadCutError.new("#{e.message} The download of #{path} from #{computer} was cut short after " \
                                 "#{written} bytes.", bytes: written, retry_after: e.retry_after)
          end
        rescue Error => e
          e
        end
        retryable = NOTHING_CHANGED.include?(err.kind) && (written.zero? || restart)
        raise err if !retryable || attempt >= @max_retries

        wait = err.retry_after || [0.5 * (2**attempt), 8.0].min
        raise err if wait > @max_retry_wait

        @sleeper.call(wait)
        restart&.call
        attempt += 1
      end
    end

    # One GET whose 200 answer streams to the block; any other answer is
    # read whole and raised as Heaven's error (a redirect included).
    def get_stream(target, &block)
      http = connect(@timeout)
      sink_failed = nil
      bytes = 0
      begin
        http.request(Net::HTTP::Get.new(target, default_headers)) do |res|
          unless res.code == "200"
            raw = res.body || ""
            answer("GET", target, res, raw)
            raise Lost, "HTTP #{res.code} from #{@base_url} without Heaven's answer."
          end
          res.read_body do |chunk|
            begin
              block.call(chunk)
            rescue Exception => e # rubocop:disable Lint/RescueException
              sink_failed = e
              raise
            end
            bytes += chunk.bytesize
          end
        end
      rescue Net::ReadTimeout, Net::WriteTimeout => e
        raise sink_failed if sink_failed

        raise Lost, "No answer within #{@timeout} seconds (#{e.class.name})."
      rescue *CONNECTION_ERRORS => e
        raise sink_failed if sink_failed

        raise Lost, "The connection failed: #{e.message}."
      ensure
        http.finish if http.started?
      end
      bytes
    end

    def remote_path(path)
      path = path.to_s
      raise ArgumentError, "A file's path in the Computer is needed, such as /srv/app.tar." if path.empty?

      path
    end

    def file_mode(mode)
      text = mode.is_a?(Integer) ? format("%04o", mode) : mode.to_s
      unless text.match?(/\A[0-7]{1,4}\z/)
        raise ArgumentError, "mode is the file's permissions in octal, such as 0o644 or \"0644\", not #{mode.inspect}."
      end

      text
    end
  end
end
