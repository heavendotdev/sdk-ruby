# frozen_string_literal: true

module Heaven
  # What the SDK adds to the generated Contract: how it reads an answer
  # strictly, and what it makes of a caller's values. Nothing here sends
  # anything.
  module Wire # :nodoc:
    REFERENCE = %w[sandbox job after].freeze

    module_function

    # An answer that an older Heaven gives too, as its type of the contract.
    # What that Heaven leaves out is nil, where the type's own +from+ raises.
    # The SDK cannot go on without the +needed+ fields, which are never null,
    # so an answer that lacks one raises.
    def answer(type, raw, *needed)
      needed.each { |name| raise KeyError, "Heaven's answer has no #{name}." if raw[name.to_s].nil? }
      fields = type.members.to_h { |name| [name, raw[name.to_s]] }
      fields[:reason] = Contract::Reason.from(fields[:reason]) if fields[:reason]
      type.new(**fields)
    end

    def job(raw, *more) = answer(Contract::Job, raw, :job, :state, :stdout, :stderr, *more)

    # A value that has to arrive as the text it is.
    def text(value, what)
      string = String.try_convert(value)
      raise ArgumentError, "#{what} must be a String. Nothing was sent." if string.nil?

      utf8 = begin
        string.encoding == Encoding::BINARY ? string.dup.force_encoding(Encoding::UTF_8) : string.encode(Encoding::UTF_8)
      rescue EncodingError
        nil
      end
      return utf8 if utf8&.valid_encoding?

      raise ArgumentError, "#{what} is not UTF-8 text. Nothing was sent."
    end

    # A path, name or argument. Linux ends one at a NUL, so what comes after
    # it would be lost.
    def literal(value, what)
      string = text(value, what)
      raise ArgumentError, "#{what} has a NUL byte. Nothing was sent." if string.include?("\0")

      string
    end

    # The command line that makes bash run a program with exactly these
    # arguments. Each one is quoted, so that bash changes none of them.
    def command_line(argv)
      list = Array.try_convert(argv)
      if list.nil? || list.empty?
        raise ArgumentError, "exec_argv takes an Array of a program and its arguments. exec takes a command line. Nothing was sent."
      end

      list.each_with_index.map { |arg, i| "'#{literal(arg, "Argument #{i}").gsub("'") { "'\\''" }}'" }.join(" ")
    end

    # Text as UTF-8, and anything else byte for byte.
    def input(value)
      utf8 = begin
        value.encoding == Encoding::BINARY ? nil : value.encode(Encoding::UTF_8)
      rescue EncodingError
        nil
      end
      utf8&.valid_encoding? ? utf8 : value.b
    end

    # The input that goes with a command.
    def stdin(value)
      return {} if value.nil?

      value.encoding == Encoding::UTF_8 ? { stdin: value } : %i[stdin encoding].zip(Contract.encoded(value)).to_h
    end

    # How much input the command has in all, and whether it takes no more.
    def input_taken(raw)
      taken = Contract::InputResult.from(raw)
      return [taken.offset, taken.closed] if taken.offset.is_a?(Integer) && taken.offset >= 0 && [true, false].include?(taken.closed)

      raise unreadable("how much input arrived")
    rescue KeyError
      raise unreadable("how much input arrived")
    end

    # The digest that an edit answers with. The next edit expects it, and an
    # empty one is no expectation.
    def digest(raw)
      found = Contract::FSEditResult.from(raw).sha256
      return found if found.is_a?(String) && found.match?(/\A[0-9a-f]{64}\z/)

      raise KeyError, "Heaven's answer has no sha256."
    end

    # A Contract::FSEntry as a SandboxEntry.
    def entry(found) = SandboxEntry.new(path: found.path, kind: found.kind, size: found.size)

    # Where output goes on. nil and "" are its start.
    def cursor(after)
      raise ArgumentError, "after is the next of an earlier read, a String." unless after.nil? || after.is_a?(String)

      after unless after.nil? || after.empty?
    end

    # How many bytes of output come before a cursor, or nil if it does not say.
    def position(after)
      return 0 if after.nil?

      Integer(after, 10) if after.match?(/\A[0-9]+\z/)
    end

    # A Contract::Job with the output after +after+. Output never goes back:
    # an answer that ends before +after+, or has bytes but ends where it
    # began, has only what was read before. Then nothing is read again, and
    # +truncated+ says that output may be missing.
    def output(job, after)
      upto = cursor(job.next)
      bytes = !(job.stdout.empty? && job.stderr.empty?)
      raise unreadable("where the output goes on") if upto.nil? && bytes
      return job.with(next: after) if upto.nil?
      return job if after.nil?

      from = position(after)
      to = position(upto)
      return job unless (from && to && to < from) || (bytes && upto == after)

      job.with(stdout: "", stderr: "", encoding: "utf-8", next: after, truncated: true)
    end

    def unreadable(what)
      Error.new("Heaven's answer does not say #{what}.", code: "no_answer", outcome_unknown: true)
    end

    # What finds a command again. It never has a key or an address of Heaven.
    def reference(sandbox, job, after) = { "sandbox" => sandbox, "job" => job, "after" => cursor(after) }.compact

    def read_reference(value)
      value = JSON.parse(value) if value.is_a?(String)
      fields = Hash.try_convert(value)&.transform_keys(&:to_s)
      if fields.nil? || !(fields.keys - REFERENCE).empty? || fields["sandbox"].nil? || fields["job"].nil?
        raise ArgumentError, "A reference has sandbox, job and perhaps after, and nothing else. Nothing was sent."
      end

      # As in JSON, null or "" for +after+ is the start.
      reference(*fields.values_at(*REFERENCE))
    rescue JSON::ParserError
      raise ArgumentError, "The reference is not JSON. Nothing was sent.", cause: nil
    end
  end
end
