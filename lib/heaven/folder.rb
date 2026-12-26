# frozen_string_literal: true

require "digest"
require "fileutils"
require "securerandom"
require "stringio"
require "zlib"

module Heaven
  # Copies a file or folder as one gzip-compressed tar stream, in the same
  # form as the hvn CLI and the sandbox. It keeps links, permissions and
  # times.
  #
  # Whatever a stream or the links in the local folder say, nothing is
  # written outside the folder that the caller named. A stream is read to its
  # end and checked before anything changes. Every parent in it is a folder
  # of its own, links are written last, and no link in the local folder is
  # followed.
  module Folder # :nodoc:
    # Every chunk of a stream but the last has this size.
    CHUNK = 512 * 1024
    # How many chunks are on their way at once.
    AT_ONCE = 4
    # Files up to this size are read before they are sent, so one that
    # changes meanwhile is read again.
    SMALL = 1024 * 1024
    WINDOWS = File::ALT_SEPARATOR == "\\"
    NOFOLLOW = (defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0) | (defined?(File::NONBLOCK) ? File::NONBLOCK : 0)

    BAD_NAME = "has a name that this copy cannot carry"
    NOT_EMPTY = "is a folder with files in it, where the copy has a file or a link"
    MOVED = "was replaced by another program during the copy"
    INVALID = "is not valid in a folder copy"
    DAMAGED = "is damaged"

    # Windows gives some names another meaning, such as con, a:b or a dot at
    # the end.
    WINDOWS_NAME = /[\\:<>"|?*\x00-\x1f]|[. ]\z|\A(con|prn|aux|nul|conin\$|conout\$|(com|lpt)[0-9\u00b9\u00b2\u00b3])\s*(\.|\z)/i

    module_function

    def refuse(name, why)
      shown = name.dup.force_encoding(Encoding::UTF_8).scrub
      Error.new("#{shown} #{why}.", code: "file_refused")
    end

    # What is at a path, without following a link there.
    def look(path)
      File.lstat(path)
    rescue Errno::ENOENT, Errno::ENOTDIR
      nil
    end

    def folder?(found) = !found.nil? && found.directory?

    def parent(name)
      cut = name.rindex("/")
      cut ? name.byteslice(0, cut) : "."
    end

    # One entry of a stream. +mtime+ is in microseconds.
    Entry = Struct.new(:name, :type, :mode, :mtime, :size, :linkname, :sparse) do
      def folder? = type == :folder
      def file? = type == :file
      def link? = type == :link
    end

    # What a stream may say, whoever made it: each name once, and only below
    # a folder of the same stream.
    class Names
      def initialize
        @folder = {}
      end

      def add(entry)
        first = @folder.empty?
        name = entry.name
        fits = if first
                 name == "." && !entry.link?
               else
                 name != "." && !@folder.key?(name) && @folder[Folder.parent(name)] == true
               end
        sound = entry.size >= 0 && !entry.sparse && entry.mtime.abs < (2**40) * 1_000_000
        raise Folder.refuse(name, INVALID) if !fits || !sound || (entry.link? && (entry.linkname.empty? || entry.size != 0))
        if !first && name.split("/", -1).any? { |part| bad_part?(part) }
          raise Folder.refuse(name, BAD_NAME)
        end

        @folder[name] = entry.folder?
        name
      end

      private

      def bad_part?(part)
        ["", ".", ".."].include?(part) || part.include?("\0") ||
          (WINDOWS && WINDOWS_NAME.match?(part.dup.force_encoding(Encoding::UTF_8).scrub))
      end
    end

    # ---- The tar format, as POSIX writes it

    BLOCK = 512
    ZERO = ("\0" * BLOCK).b.freeze
    TYPES = { "0" => :file, "\0" => :file, "5" => :folder, "2" => :link }.freeze
    KINDS = { file: "0", folder: "5", link: "2" }.freeze
    # The largest number that an octal field of 12 bytes holds.
    OCTAL = (8**11) - 1

    # Writes entries in the format that Go's archive/tar reads as PAX.
    class TarWriter
      def initialize(io)
        @io = io
      end

      # +content+ is a String or something that reads +size+ bytes.
      def add(entry, content = nil)
        records = {}
        records["path"] = entry.name unless fits?(entry.name)
        records["linkpath"] = entry.linkname unless fits?(entry.linkname)
        seconds, micros = entry.mtime.divmod(1_000_000)
        records["mtime"] = pax_time(entry.mtime) if !micros.zero? || seconds.negative? || seconds > OCTAL
        records["size"] = entry.size.to_s if entry.size > OCTAL
        unless records.empty?
          data = records.map { |key, value| record(key, value) }.join.b
          @io.write(header("././@PaxHeader", "x", 0o644, 0, data.bytesize, ""))
          write_padded(data)
        end
        @io.write(header(entry.name, KINDS.fetch(entry.type), entry.mode, seconds.clamp(0, OCTAL),
                         [entry.size, OCTAL].min, entry.linkname))
        return unless entry.file?

        if content.is_a?(String)
          write_padded(content)
        else
          left = entry.size
          while left.positive?
            part = content.read([left, 256 * 1024].min)
            @io.write(part)
            left -= part.bytesize
          end
          pad(entry.size)
        end
      end

      def close
        @io.write(ZERO * 2)
      end

      private

      def fits?(name) = name.bytesize <= 100 && name.ascii_only?

      def write_padded(data)
        @io.write(data)
        pad(data.bytesize)
      end

      def pad(size)
        rest = size % BLOCK
        @io.write(ZERO.byteslice(0, BLOCK - rest)) unless rest.zero?
      end

      def pax_time(micros)
        sign = micros.negative? ? "-" : ""
        whole, part = micros.abs.divmod(1_000_000)
        format("%s%d.%06d", sign, whole, part)
      end

      # "LENGTH key=value\n", where LENGTH counts itself.
      def record(key, value)
        body = " #{key}=".b + value.b + "\n".b
        length = body.bytesize
        length += 1 until (length.to_s.bytesize + body.bytesize) == length
        length.to_s.b + body
      end

      def header(name, kind, mode, mtime, size, linkname)
        fields = [field(name, 100), octal(mode, 8), octal(0, 8), octal(0, 8), octal(size, 12), octal(mtime, 12),
                  " " * 8, kind, field(linkname, 100), "ustar\0", "00", field("", 32), field("", 32),
                  octal(0, 8), octal(0, 8), field("", 155), field("", 12)]
        block = fields.map(&:b).join
        sum = block.bytes.sum
        block[148, 8] = format("%06o\0 ", sum).b
        block
      end

      def field(text, width) = text.b.byteslice(0, width).ljust(width, "\0")

      def octal(number, width) = format("%0#{width - 1}o\0", number)
    end

    # Reads entries and refuses a header that no copy has before acting on it.
    class TarReader
      def initialize(io)
        @io = io
      end

      # Gives the block each Entry and something that reads its content.
      def each
        pax = {}
        loop do
          block = take(BLOCK, true)
          return if block.nil? || block == ZERO

          check(block)
          kind = block.byteslice(156, 1)
          size = number(block.byteslice(124, 12))
          if kind == "x"
            raise Folder.refuse(name_of(block), INVALID) if size > 1024 * 1024 || size.negative?

            pax = parse(take_padded(size))
            next
          end
          type = TYPES[kind] or raise Folder.refuse(name_of(block), INVALID)
          entry = entry(block, type, size, pax)
          pax = {}
          content = Content.new(self, entry.file? ? entry.size : 0)
          yield entry, content
          content.skip
          rest = (entry.file? ? entry.size : 0) % BLOCK
          take(BLOCK - rest) unless rest.zero?
        end
      end

      # Exactly +size+ bytes, or nil at the end of a stream that ends between
      # two entries.
      def take(size, at_end = false)
        data = @io.read(size)
        return nil if at_end && data.nil?
        raise Folder.refuse("The copy", DAMAGED) if data.nil? || data.bytesize != size

        data.b
      end

      private

      def take_padded(size)
        data = size.zero? ? "".b : take(size)
        rest = size % BLOCK
        take(BLOCK - rest) unless rest.zero?
        data
      end

      def check(block)
        stored = number(block.byteslice(148, 8))
        plain = block.dup
        plain[148, 8] = " " * 8
        unsigned = plain.bytes.sum
        signed = plain.unpack("c*").sum
        raise Folder.refuse("The copy", DAMAGED) unless [unsigned, signed].include?(stored)
      end

      def name_of(block)
        name = block.byteslice(0, 100).sub(/\0.*/m, "")
        prefix = block.byteslice(345, 155).sub(/\0.*/m, "")
        block.byteslice(257, 6) == "ustar\0" && !prefix.empty? ? "#{prefix}/#{name}".b : name.b
      end

      def entry(block, type, size, pax)
        name = (pax["path"] || name_of(block)).b
        # A folder can end in a slash.
        name = name.sub(%r{/+\z}, "") if type == :folder && name.length > 1
        linkname = (pax["linkpath"] || block.byteslice(157, 100).sub(/\0.*/m, "")).b
        if pax.key?("size")
          raise ArgumentError unless /\A[0-9]{1,20}\z/.match?(pax["size"])

          size = Integer(pax["size"], 10)
        end
        mtime = number(block.byteslice(136, 12)) * 1_000_000
        if pax.key?("mtime")
          raise ArgumentError unless /\A-?[0-9]{1,20}(\.[0-9]{0,9})?\z/.match?(pax["mtime"])

          mtime = (Rational(pax["mtime"]) * 1_000_000).round
        end
        mode = number(block.byteslice(100, 8)) & 0o7777
        Entry.new(name, type, mode, mtime, size, linkname, pax.keys.any? { _1.start_with?("GNU.sparse.") })
      rescue ArgumentError
        raise Folder.refuse(name || "The copy", INVALID)
      end

      # Records "LENGTH key=value\n".
      def parse(data)
        records = {}
        until data.empty?
          length, = data.split(" ", 2)
          size = Integer(length, 10)
          raise ArgumentError unless size.positive? && size <= data.bytesize

          record = data.byteslice(0, size)
          data = data.byteslice(size, data.bytesize - size)
          raise ArgumentError unless record.end_with?("\n")

          key, value = record.byteslice(length.bytesize + 1, size - length.bytesize - 2).split("=", 2)
          raise ArgumentError if value.nil?

          records[key] = value
        end
        records
      rescue ArgumentError, TypeError
        raise Folder.refuse("The copy", INVALID)
      end

      # Octal, or base-256 when the first bit is set.
      def number(raw)
        if raw.getbyte(0) & 0x80 != 0
          value = raw.bytes.each_with_index.sum do |byte, i|
            (i.zero? ? byte & 0x7F : byte) << (8 * (raw.bytesize - 1 - i))
          end
          raw.getbyte(0) & 0x40 != 0 ? value - (1 << ((8 * raw.bytesize) - 1)) : value
        else
          digits = raw.delete("\0 ")
          digits.empty? ? 0 : Integer(digits, 8)
        end
      rescue ArgumentError
        raise Folder.refuse("The copy", DAMAGED)
      end
    end

    # The content of one entry, read in pieces.
    class Content
      def initialize(reader, size)
        @reader = reader
        @left = size
      end

      def read(most)
        return nil if @left.zero?

        part = @reader.take([most, @left].min)
        @left -= part.bytesize
        part
      end

      def skip
        nil while read(256 * 1024)
      end
    end

    # ---- Reading a local file or folder

    # A file of a known size. One that becomes shorter ends the copy.
    class Exactly
      def initialize(file, name, size)
        @file = file
        @name = name
        @left = size
      end

      def read(size)
        part = @file.read([size, @left].min) || "".b
        if part.empty? && @left.positive?
          raise Folder.refuse(@name, "became shorter while it was read. Copy it again once nothing writes to it")
        end

        @left -= part.bytesize
        part
      end
    end

    # Writes the tar stream of a file or folder. It never follows a link
    # inside the folder.
    class Packer
      def initialize(tar)
        @tar = tar
        @files = 0
        @skipped = []
        @changed = []
      end

      def pack(source)
        found = File.stat(source)
        if found.directory?
          folder(".", source, found)
        elsif found.file?
          file(".", source, found)
        else
          raise Folder.refuse(source, "is not a file or a folder")
        end
        [@files, @skipped, @changed]
      end

      private

      def add(name, type, found, size: 0, target: "", content: nil)
        mode = found.mode & (WINDOWS ? 0o755 : 0o777)
        mtime = (found.mtime.to_r * 1_000_000).round
        @tar.add(Entry.new(name.b, type, mode, mtime, size, target.b, false), content)
      end

      def folder(name, path, found)
        add(name, :folder, found)
        begin
          names = Dir.children(path).sort_by(&:b)
        rescue Errno::ENOENT, Errno::ENOTDIR
          return # it went away
        end
        names.each do |base|
          child = name == "." ? base.b : name.b + "/".b + base.b
          below = File.join(path, base)
          raise Folder.refuse(child, BAD_NAME) if WINDOWS && WINDOWS_NAME.match?(base)

          now = Folder.look(below) or next
          if Folder.folder?(now)
            folder(child, below, now)
          elsif now.file?
            file(child, below, now)
          elsif now.symlink?
            begin
              add(child, :link, now, target: File.readlink(below))
              @files += 1
            rescue Errno::ENOENT
              nil
            end
          else
            @skipped << child.dup.force_encoding(Encoding::UTF_8).scrub
          end
        end
      end

      def file(name, path, listed)
        flags = File::RDONLY | (name == "." ? 0 : NOFOLLOW)
        begin
          handle = File.open(path, flags, binmode: true)
        rescue Errno::ENOENT
          return
        rescue SystemCallError
          if name != "." && !(Folder.look(path) || listed).file?
            changed(name) # a link took its place
            return
          end
          raise
        end
        begin
          found = handle.stat
          if name != "." && found.ino != listed.ino
            now = Folder.look(path)
            if now.nil? || !now.file? || now.ino != found.ino
              changed(name)
              return
            end
          end
          same = false
          if found.size <= SMALL
            data = "".b
            3.times do
              before = found
              handle.seek(0)
              data = handle.read(before.size + 1) || "".b
              found = handle.stat
              same = unchanged?(before, found) && data.bytesize == before.size
              break if same
            end
            add(name, :file, found, size: data.bytesize, content: data)
          else
            add(name, :file, found, size: found.size, content: Exactly.new(handle, name, found.size))
            same = unchanged?(found, handle.stat)
          end
        ensure
          handle.close
        end
        @files += 1
        changed(name) unless same
      end

      def changed(name) = @changed << name.dup.force_encoding(Encoding::UTF_8).scrub

      def unchanged?(before, now) = before.size == now.size && before.mtime == now.mtime
    end

    # ---- Writing a local file or folder

    def entries(staged, &)
      Zlib::GzipReader.open(staged) do |plain|
        TarReader.new(plain).each(&)
      ensure
        # A stream that was refused before its end is put back, so that
        # closing it is quiet.
        begin
          plain.rewind
        rescue Zlib::Error, IOError, SystemCallError
          nil
        end
      end
    rescue Zlib::Error, EOFError
      raise refuse("The copy", DAMAGED)
    end

    # Read the whole stream, with its number of files, and compare it with
    # what is at +target+, so that a copy which cannot work changes nothing.
    def check(staged, target, files)
      names = Names.new
      real = {} # folders of the stream that are there already
      entries(staged) do |entry, _|
        name = names.add(entry)
        files -= 1 unless entry.folder?
        if name == "."
          if File.exist?(target)
            unless entry.folder? ? File.directory?(target) : File.file?(target)
              raise refuse(target, entry.folder? ? "is not a folder" : "is not a file")
            end

            real["."] = true if entry.folder?
          end
          next
        end
        path = File.join(target.b, name)
        next unless real[parent(name)] && folder?(look(path))

        if entry.folder?
          real[name] = true
        elsif !Dir.empty?(path)
          raise refuse(name, NOT_EMPTY)
        end
      end
      raise refuse("The copy", "is not complete") unless files.zero?
    end

    # Windows lets few accounts make a link.
    class NoLinks < StandardError; end

    # Writes a stream that #check has accepted. Each file takes its name only
    # once it is complete.
    class Unpacker
      attr_reader :files, :skipped

      def initialize
        @root = "".b
        # The folders of this copy, by their identity on the disk. Before and
        # after something is made in a folder, its path must still lead to
        # that same folder.
        @known = {}
        # The names that were written, by what they have in common, and the
        # names that were left out.
        @written = {}
        @left = {}
        @files = 0
        @skipped = []
      end

      def unpack(staged, target)
        names = Names.new
        folders = []
        links = []
        Folder.entries(staged) do |entry, content|
          name = names.add(entry)
          if name == "."
            if entry.folder? && !File.directory?(target)
              Dir.mkdir(target, 0o700)
              folders << [name, entry]
            end
            # The name can be a link to the file, as for any other program.
            real = File.realdirpath(target).b
            @root = entry.folder? ? real : File.dirname(real)
            @known["."] = identity(".")
            file(File.basename(real), entry, content) if entry.file?
          elsif @left[Folder.parent(name)] || (!entry.link? && taken?(name) && !(entry.folder? && identity(name)))
            leave(name) # but two folders become one
          elsif entry.folder?
            folder(name)
            folders << [name, entry]
          elsif entry.link?
            links << [name, entry]
          else
            file(name, entry, content)
          end
        end
        # Links come last, so nothing in the stream is ever written through one.
        links.each { |name, entry| taken?(name) ? leave(name) : link(name, entry.linkname) }
        # Folders get their own mode and time after everything inside them.
        folders.reverse_each do |name, entry|
          still(name)
          File.chmod(entry.mode & 0o777, at(name))
          dress(at(name), entry)
        end
      end

      private

      def at(name) = name == "." ? @root : File.join(@root, name)

      def identity(name)
        found = Folder.look(at(name))
        Folder.folder?(found) ? [found.dev, found.ino] : nil
      end

      # Whether an earlier name of the stream has the place of this one. macOS
      # and Windows give README and readme one place, and macOS both ways to
      # write an accent. The disk decides about names that are alike.
      def taken?(name)
        alike = name.dup.force_encoding(Encoding::UTF_8).scrub.unicode_normalize(:nfd).downcase(:fold).unicode_normalize(:nfd)
        earlier = (@written[alike] ||= [])
        found = Folder.look(at(name)) unless earlier.empty?
        return true if found && earlier.any? do |other|
          there = Folder.look(at(other))
          there && [there.dev, there.ino] == [found.dev, found.ino]
        end

        earlier << name
        false
      end

      # Write nothing under this name. What is below a folder that is left goes
      # with it and is not named.
      def leave(name)
        skip(name) unless @left[Folder.parent(name)]
        @left[name] = true
      end

      def skip(name) = @skipped << name.dup.force_encoding(Encoding::UTF_8).scrub

      def still(name)
        raise Folder.refuse(at(name), MOVED) if @known[name].nil? || identity(name) != @known[name]
      end

      def folder(name)
        still(Folder.parent(name))
        path = at(name)
        found = Folder.look(path)
        if found && !Folder.folder?(found)
          File.unlink(path)
          found = nil
        end
        if found.nil?
          Dir.mkdir(path, 0o700)
        elsif found.mode & 0o700 != 0o700
          File.chmod((found.mode & 0o7777) | 0o700, path)
        end
        @known[name] = identity(name)
      end

      # A path beside +name+ for what takes its name once it is done.
      def temporary(name)
        made = File.join(at(Folder.parent(name)), ".heaven-#{SecureRandom.uuid}")
        still(Folder.parent(name))
        begin
          yield made
          still(Folder.parent(name))
          if Folder.folder?(Folder.look(at(name)))
            begin
              Dir.rmdir(at(name)) # only an empty one goes
            rescue SystemCallError
              raise Folder.refuse(name, NOT_EMPTY)
            end
          end
          File.rename(made, at(name))
        rescue Exception # rubocop:disable Lint/RescueException
          begin
            File.unlink(made)
          rescue SystemCallError
            nil
          end
          raise
        end
        @files += 1
      end

      def file(name, entry, content)
        temporary(name) do |made|
          File.open(made, File::WRONLY | File::CREAT | File::EXCL, 0o600, binmode: true) do |out|
            there = Folder.look(made)
            raise Folder.refuse(at(name), MOVED) if there.nil? || there.ino != out.stat.ino

            still(Folder.parent(name))
            while (part = content.read(256 * 1024))
              out.write(part)
            end
            out.chmod(entry.mode & 0o777)
          end
          dress(made, entry)
        end
      end

      def link(name, target)
        temporary(name) do |made|
          File.symlink(target, made)
        rescue NotImplementedError, SystemCallError
          raise unless WINDOWS

          skip(name)
          raise NoLinks
        end
      rescue NoLinks
        nil
      end

      # Give a file or folder its time, never through a link.
      def dress(path, entry)
        time = Time.at(Rational(entry.mtime, 1_000_000))
        begin
          File.lutime(time, time, path)
        rescue NotImplementedError
          File.utime(time, time, path)
        end
      end
    end

    # ---- The copy

    # One copy, which the sandbox knows by its ID. It knows a repeated step by
    # its offset, so a lost answer does no harm.
    class Copy
      # +exact+ is for a copy whose error says whether it changed a file in the
      # sandbox. Only the commit of an upload can.
      def initialize(client, sandbox, direction, remote, exact: false)
        @client = client
        @sandbox = sandbox
        @transfer = { id: SecureRandom.uuid, direction: direction, path: remote }
        @exact = exact
        @run = nil
        # Whether an upload was told to put its files in place.
        @placing = false
        @stopped = false
        @threads = []
        @lock = Mutex.new
      end

      def start = step("start")

      def deliver(offset, data) = step("chunk", data, offset: offset)

      # The chunk at an offset, and whether more follows.
      def receive(offset)
        loop do
          reply = step("chunk", offset: offset)
          data = reply.data.to_s
          # Nothing yet means that the sandbox still reads its files.
          return [data, reply.growing ? true : false] if !data.empty? || !reply.growing
        end
      end

      # Have the sandbox check the stream and, for an upload, put it in place.
      def commit(digest)
        loop do
          reply = step("commit", digest: digest)
          return reply unless reply.growing
        end
      rescue Error => e
        raise unless @placing && e.outcome_unknown?

        raise e.exception("#{e.message} The copy may be in place, so look at the path before you send it again.")
      end

      # Run a step in a thread of its own, which gets +args+. The copy keeps
      # track of it.
      def later(*args, &)
        thread = Thread.new(*args, &)
        thread.report_on_exception = false
        @lock.synchronize { @threads << thread }
        thread
      end

      # End what is under way, and let the sandbox forget the copy.
      def abort
        @stopped = true
        @lock.synchronize { @threads.dup }.each(&:kill)
        return unless @run

        ends = Clock.now + 5
        begin
          step("abort", remaining: lambda {
            left = ends - Clock.now
            raise Error.new("The copy was stopped.", code: "file_refused") if left <= 0

            left
          })
        rescue Error
          nil
        end
      end

      def done = @lock.synchronize { @threads.dup }.each(&:kill)

      private

      def going_on
        raise Error.new("The copy was stopped.", code: "file_refused") if @stopped

        Client::RECONNECT
      end

      def step(step, data = nil, remaining: nil, **fields)
        request = Contract.transfer_request(@sandbox, transfer: { **@transfer, step: step, **fields }, data: data, run: @run)
        places = @transfer[:direction] == "unpack" && step == "commit"
        request = request.with(idempotency: "read") if @exact && !places
        # A commit that is still under way is sent again. Whatever comes back
        # then, even a refusal, the first one may have changed files.
        unsure = places && @placing
        @placing ||= places
        # The copy's ID says what a repeated step is about. A key would only
        # tell the caller of a failed copy to send one that no copy takes.
        reply = @client.call(request, idempotency_key: false, unsure: unsure, remaining: remaining || method(:going_on),
                                      reconnect: @run && remaining.nil? ? Client::RECONNECT : 0) { Contract::TransferResult.from(_1) }
        @run = reply.run
        reply
      rescue KeyError
        raise Error.new("Heaven's answer about the copy is not complete. Try again in a moment.", code: "no_answer")
      end
    end

    # Takes the stream and sends it in chunks, a few at once.
    class Chunks
      def initialize(copy)
        @copy = copy
        @sending = []
        @part = "".b
        @offset = 0
        @failed = false
        @sum = Digest::SHA256.new
      end

      def write(*parts)
        parts.sum do |data|
          data = data.to_s.b
          # gzip writes its end whatever happened.
          next data.bytesize if @failed

          @sum << data
          @part << data
          while @part.bytesize >= CHUNK
            send_chunk(@part.byteslice(0, CHUNK))
            @part = @part.byteslice(CHUNK, @part.bytesize - CHUNK)
          end
          data.bytesize
        end
      end

      def stop = @failed = true

      def finish
        send_chunk(@part) unless @part.empty?
        settle until @sending.empty?
        @sum.hexdigest
      end

      private

      def send_chunk(chunk)
        settle while @sending.size >= AT_ONCE
        @sending << @copy.later(@offset, chunk) { @copy.deliver(_1, _2) }
        @offset += chunk.bytesize
      end

      def settle
        @sending.shift.value
      rescue Exception # rubocop:disable Lint/RescueException
        @failed = true
        raise
      end
    end

    # Asks for the chunks of a stream, a few at once, and gives them in order.
    class Arriving
      def initialize(copy)
        @copy = copy
        @asked = []
        @offset = 0
        @more = true
        @sum = Digest::SHA256.new
        @chunk = StringIO.new
      end

      # The next chunk, or nil after the last.
      def next_chunk
        return unless @more

        while @asked.size < AT_ONCE
          @asked << @copy.later(@offset) { @copy.receive(_1) }
          @offset += CHUNK
        end
        data, @more = @asked.shift.value
        @sum << data
        data
      end

      # Up to +size+ bytes, as IO#readpartial, which Zlib::GzipReader reads
      # with.
      def readpartial(size, _buffer = nil)
        until (data = @chunk.read(size))
          @chunk = StringIO.new(next_chunk || raise(EOFError))
        end
        data
      end

      # The digest of the whole stream, once what was asked for past its end
      # has come.
      def finish
        @asked.each do |late|
          late.value
        rescue Error
          nil
        end
        @sum.hexdigest
      end
    end

    def copying(client, sandbox, direction, remote, exact: false)
      copy = Copy.new(client, sandbox, direction, remote, exact: exact)
      begin
        copy.start
        yield copy
      rescue Exception # rubocop:disable Lint/RescueException
        copy.abort
        raise
      ensure
        copy.done
      end
    end

    def upload(client, sandbox, local, remote)
      File.stat(local)
      sending(client, sandbox, remote) { |tar| Packer.new(tar).pack(local) }
    end

    # Write +bytes+ to one file of any size, without a file on this computer.
    # An error says whether the file can have changed.
    def write(client, sandbox, remote, bytes)
      # Only root can read the file, as after a write in one request.
      entry = Entry.new(".", :file, 0o600, (Time.now.to_r * 1_000_000).round, bytes.bytesize, "", false)
      sending(client, sandbox, remote, exact: true) do |tar|
        tar.add(entry, StringIO.new(bytes))
        [1, [], []]
      end
      bytes.bytesize
    end

    # Send what the block gives a TarWriter. The block returns the number of
    # files and the names that were skipped or changed.
    def sending(client, sandbox, remote, exact: false)
      copying(client, sandbox, "unpack", remote, exact: exact) do |copy|
        chunks = Chunks.new(copy)
        plain = Zlib::GzipWriter.new(chunks, 1)
        begin
          tar = TarWriter.new(plain)
          report = yield tar
          tar.close
          plain.finish
        rescue Exception # rubocop:disable Lint/RescueException
          chunks.stop
          begin
            plain.finish unless plain.closed?
          rescue StandardError
            nil
          end
          raise
        end
        written = copy.commit(chunks.finish).files || 0
        if written != report[0]
          raise refuse("The copy", "is not complete: the sandbox wrote #{written} of #{report[0]} files")
        end

        SandboxCopy.new(*report)
      end
    end

    def download(client, sandbox, remote, local)
      target = File.expand_path(local)
      # The whole stream waits beside the target, so a copy that fails
      # changes nothing.
      staged = File.join(File.dirname(target), ".heaven-#{SecureRandom.uuid}.part")
      copying(client, sandbox, "pack", remote) do |copy|
        FileUtils.mkdir_p(File.dirname(target))
        stream = Arriving.new(copy)
        File.open(staged, File::WRONLY | File::CREAT | File::EXCL, 0o600, binmode: true) do |part|
          while (data = stream.next_chunk)
            part.write(data)
          end
        end
        reply = copy.commit(stream.finish)
        check(staged, target, reply.files || 0)
        unpacker = Unpacker.new
        unpacker.unpack(staged, target)
        SandboxCopy.new(unpacker.files, unpacker.skipped + (reply.skipped || []), reply.changed || [])
      end
    ensure
      begin
        File.unlink(staged) if staged
      rescue Errno::ENOENT
        nil
      end
    end

    # Read one file of any size into a String, without a file on this computer,
    # and return it with whether it changed meanwhile. A folder is refused at
    # its first bytes, whatever is in it.
    def read(client, sandbox, remote)
      copying(client, sandbox, "pack", remote, exact: true) do |copy|
        stream = Arriving.new(copy)
        plain = Zlib::GzipReader.new(stream)
        names = Names.new
        bytes = "".b
        TarReader.new(plain).each do |entry, content|
          names.add(entry)
          raise refuse(remote, "leads to a folder and not to a file") if entry.folder?

          while (part = content.read(256 * 1024))
            bytes << part
          end
        end
        # To the end of the stream, which has the checksum of the rest.
        nil while plain.read(256 * 1024)
        plain.finish
        reply = copy.commit(stream.finish)
        raise refuse("The copy", "is not complete") unless reply.files == 1

        [bytes, !reply.changed.to_a.empty?]
      end
    rescue Zlib::Error
      raise refuse("The copy", DAMAGED)
    end
  end
end
