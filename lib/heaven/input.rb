# frozen_string_literal: true

module Heaven
  # How far the open input of a command is.
  # [offset] how many bytes the command has taken in all. nil once it takes no
  #          more, because Heaven may then only repeat what it was asked.
  # [closed] true once the command takes no more: its input was ended, it
  #          closed its input or ended, or it was started without stdin_open.
  SandboxStdin = Data.define(:offset, :closed)

  # The open standard input of one command. All handles that come from the
  # same Sandbox#exec share it, so that their writes go one after another.
  #
  # Every part says where in the whole input it begins, and Heaven skips what
  # the command already has. So a part whose answer was lost goes again byte
  # for byte. Skipping is only right for the same bytes. A program that does
  # not know what the command already has must say where its own bytes begin.
  class JobInput # :nodoc:
    # How long Heaven holds the answer while the command is slow to read, in
    # seconds.
    HOLD = 10
    # The first and the longest pause after an answer without progress.
    PAUSE = Wait::POLL
    LONGEST = 5
    private_constant :HOLD, :PAUSE, :LONGEST

    # +offset+ is 0 for a command that this program has just started, and nil
    # for one that can have input already.
    def initialize(api, sandbox, job, offset = nil)
      @api = api
      @sandbox = sandbox
      @job = job
      # Where the next byte of this program goes.
      @at = offset
      # What the command had when the caller said where to begin. The bytes
      # from there up to here are the same ones again.
      @known = 0
      @closed = false
      # What a write that did not finish was sending, and where it began.
      @unfinished = nil
      @from = nil
      @lock = Mutex.new
      @free = ConditionVariable.new
      @turn = nil
    end

    def write(handle, data, at, timeout)
      string = String.try_convert(data)
      raise ArgumentError, "write_stdin takes a String. Nothing was sent." if string.nil?

      check(at)
      bytes = Wire.input(string).b
      alone(handle, timeout) do |limit|
        raise closed(bytes) if @closed

        if bytes.empty? && at.nil?
          offset(limit)
        else
          raise unfinished if @unfinished && (at ? bytes.empty? : bytes != @unfinished)

          again = @unfinished && at.nil?
          place(limit, at) unless again
          send_all(limit, bytes, again)
        end
      end
    end

    def close(handle, at, timeout)
      check(at)
      alone(handle, timeout) do |limit|
        raise(@closed ? closed(@unfinished) : unfinished) if @unfinished

        finish(limit, at) unless @closed
        nil
      end
    end

    def status(handle, timeout)
      alone(handle, timeout) do |limit|
        has, = probe(limit) unless @closed
        SandboxStdin.new(offset: @closed ? nil : has, closed: @closed)
      end
    end

    private

    def check(at)
      return if at.nil? || (at.is_a?(Integer) && !at.negative?)

      raise ArgumentError, "at is a number of bytes from the start of the input. Nothing was sent."
    end

    # One caller at a time, for as long as +timeout+ allows.
    def alone(handle, timeout)
      limit = Wait.new(timeout)
      limit.handle = handle
      mine = Object.new
      @lock.synchronize do
        @free.wait(@lock, [limit.remaining, 60].min) while @turn
        @turn = mine
      end
      yield limit
    rescue SandboxTimeout
      raise SandboxTimeout.new(handle, "The command did not take the input in time. It goes on running and waits for more. " \
                                       "Make the same call again to go on. No byte arrives twice.")
    ensure
      @lock.synchronize do
        @turn = nil if @turn.equal?(mine)
        @free.signal unless @turn
      end
    end

    # Ask how much the command has, without sending anything. It changes
    # nothing about a write that did not finish.
    def probe(limit)
      has, @closed = ask(limit, @at || 0, "", false)
      [has, @closed]
    end

    # How much the command has, which must still take input.
    def offset(limit)
      has, over = probe(limit)
      raise closed if over

      has
    end

    # Settle where the next bytes go.
    def place(limit, at)
      return if @unfinished.nil? && @at && (at.nil? || at == @at)

      has = offset(limit)
      if at.nil? && has.positive?
        raise position("Command #{@job} already has #{has} bytes of input. Say where these begin: at: 0 to send the same input " \
                       "again from its start, or at: #{has} to go on after what it has.")
      end
      if at && at > has
        raise position("Command #{@job} has only #{has} bytes of input, so nothing can begin at #{at}. Send what comes after them first.")
      end
      @at = at || 0
      @known = has
      @unfinished = nil
    end

    def send_all(limit, bytes, again)
      unless again
        @from = @at
        @unfinished = bytes
      end
      stalls = 0
      until @at == @from + bytes.bytesize
        asked = Clock.now
        stalls = send_part(limit, bytes.byteslice(@at - @from, Contract::MAX_INPUT_BYTES)) ? 0 : stalls + 1
        rest(limit, asked, stalls)
      end
      @unfinished = nil
      @at
    end

    # Send one part, and return whether the command took any of it.
    def send_part(limit, bytes)
      has, @closed = ask(limit, @at, bytes, false)
      # The offset of a closed input can be the one that was just sent, so it
      # does not say what arrived.
      raise closed(@unfinished) if @closed

      ends = @at + bytes.bytesize
      raise conflict(has) unless has.between?(@at, [ends, @known].max)

      moved = has > @at
      @at = [has, ends].min
      moved
    end

    def finish(limit, at)
      if @at.nil? || at
        has, over = probe(limit)
        return if over
        raise position("Command #{@job} has #{has} bytes of input. To end it there, pass at: #{has}.") unless has == at.to_i

        @at = @known = has
      end
      if @at < @known
        raise position("Command #{@job} has #{@known} bytes of input, and you sent only the first #{@at} of them again. Send the rest first.")
      end

      stalls = 0
      loop do
        asked = Clock.now
        has, @closed = ask(limit, @at, "", true)
        return if @closed
        raise conflict(has) unless has == @at

        rest(limit, asked, stalls += 1)
      end
    end

    # Heaven usually holds an answer until something moves. After one that
    # came at once without that, wait longer each time.
    def rest(limit, asked, stalls)
      return if stalls.zero?

      pause = [PAUSE * (2**[stalls - 1, 5].min), LONGEST].min - (Clock.now - asked)
      Clock.sleep([pause, limit.remaining].min) if pause.positive?
    end

    def ask(limit, offset, bytes, last)
      Wire.input_taken(@api.client.call(Contract.input_request(@sandbox, @job, offset: offset, data: bytes, end: last),
                                        idempotency_key: false, hold: HOLD, remaining: limit.method(:remaining),
                                        reconnect: Client::RECONNECT))
    rescue SandboxTimeout
      raise
    rescue Error => e
      e.job = @job
      raise unless e.outcome_unknown?

      raise e.exception("#{e.message} Make the same call again to go on. No byte arrives twice.")
    end

    def closed(bytes = nil)
      doubt = " How much of the last #{bytes.bytesize} bytes arrived is not known." if bytes && !bytes.empty?
      Error.new("Command #{@job} takes no more input. It ended, its input was closed or it was started without stdin_open.#{doubt} " \
                "Its result says what became of it.", code: "stdin_closed", job: @job)
    end

    def unfinished
      Error.new("The last write_stdin did not finish, and some of its #{@unfinished.bytesize} bytes may have arrived. " \
                "Call write_stdin with the same bytes to go on, or say with at: where other bytes begin.",
                code: "stdin_conflict", job: @job, outcome_unknown: true)
    end

    def position(message) = Error.new("#{message} Nothing was sent.", code: "stdin_offset", job: @job)

    def conflict(has)
      Error.new("Command #{@job} has #{has} bytes of input, which is not what this program sent. Another one may be writing, " \
                "and some of these bytes may be missing.", code: "stdin_conflict", job: @job)
    end
  end
end
