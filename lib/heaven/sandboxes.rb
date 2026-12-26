# frozen_string_literal: true

module Heaven
  # Why something is in a state that you did not ask for. Branch on +code+
  # and show +message+.
  SandboxReason = Data.define(:code, :message) do
    def self.from(reason) = reason && new(code: reason.code, message: reason.message) # :nodoc:
  end

  # What Sandbox#upload or Sandbox#download copied.
  # [files] the number of files and links.
  # [skipped] sockets, pipes and devices, which cannot be copied, and after a
  #           download names that this computer cannot tell from an earlier
  #           one, such as readme after README.
  # [changed] files that a program wrote to during the copy. Check them.
  SandboxCopy = Data.define(:files, :skipped, :changed)

  # The wait ended first. Heaven carries on, so you can call +handle.wait+
  # again. +handle+ is the sandbox or command as it was last seen.
  class SandboxTimeout < Error
    attr_reader :handle

    def initialize(handle, message = "The wait ended before the work did. The work carries on. " \
                                     "Call wait on this error's handle to go on waiting.")
      @handle = handle
      # A start that waits for room, for example, says so.
      message = "#{message} Last reported: #{handle.reason.message}" if handle.respond_to?(:reason) && handle.reason
      super(message, code: "timeout")
    end
  end

  # A change or a command ended without its result. +handle+ is the sandbox or
  # command as it ended.
  class SandboxFailed < Error
    attr_reader :handle

    def initialize(handle, message)
      @handle = handle
      if handle.is_a?(SandboxJob)
        super(message, code: "job_failed", state: handle.state, job: handle.id)
      else
        super(message, code: "sandbox_failed", state: handle.state, run: handle.run)
      end
    end
  end

  # The end of a wait, and when its last request began.
  class Wait # :nodoc:
    POLL = 0.25

    attr_accessor :last, :handle

    def initialize(timeout)
      @end = timeout ? Clock.now + timeout : Float::INFINITY
      @last = -Float::INFINITY
      @handle = nil
    end

    def remaining
      left = @end - Clock.now
      raise SandboxTimeout, @handle if left <= 0

      left
    end

    # Whole seconds for Heaven to hold an answer that must arrive a second
    # before the wait ends.
    def hold = [[Contract::MAX_WAIT_SECONDS, @end - Clock.now - 1].min.floor, 0].max

    # The same for a request, which leaves out 0.
    def wait_seconds(longest = hold) = [longest, hold].min.then { _1 if _1.positive? }

    # How long to hold the answer to the request that starts the work.
    def first(holds, longest = Contract::MAX_WAIT_SECONDS)
      @last = Clock.now
      wait_seconds(longest) if holds
    end

    # How long to wait before the next read. One that Heaven holds goes at
    # once, but no sooner than a poll after the request before it.
    def pause
      left = remaining
      pause = hold.positive? ? POLL - (Clock.now - @last) : POLL
      [[pause, left].min, 0].max
    end
  end

  # The sandboxes of the project that the key belongs to. Use Client#sandboxes.
  class Sandboxes
    # The least time between two reads of output that is still being written.
    OUTPUT = 0.1
    POLL = Wait::POLL
    # How long the answer that makes a sandbox may take after the caller
    # stopped waiting for it, so that its ID is not lost.
    GRACE = 10
    # The states of a new sandbox that has not run yet.
    UNUSED = %w[queued starting].freeze
    private_constant :OUTPUT, :POLL, :GRACE, :UNUSED

    attr_reader :client # :nodoc:

    def initialize(client)
      @client = client
    end

    # Create a sandbox and wait until it runs. If it does not start within
    # +timeout+ seconds, it is deleted and this raises. Set +wait+ to false to
    # get the sandbox as soon as Heaven has accepted it, and to delete it
    # yourself.
    #
    # [size] small, medium or large.
    # [nested] lets it run virtual machines. Its memory cannot be saved.
    # [stop_after_seconds] sets an end time. The files are kept.
    # [idle_timeout_seconds] pauses it after this long without use. 0 is never.
    # [labels] names and values to find it by.
    # [budget_micros] the most that all its runs may cost together, in
    #                 millionths of a US dollar.
    # [outbound] off, integrations or the only hosts it may reach, such as
    #            domains:github.com,*.example.org.
    # [snapshot] what to start from. It keeps its own size, mode and limits.
    # [queue_timeout_seconds] how long Heaven may keep the start waiting for
    #                         room, from 1 to 86400. After that the start
    #                         ends without running or costing anything.
    #                         Without it a start can wait for 24 hours.
    # [idempotency_key] makes a repeat of this create answer the same sandbox.
    #                   One that has run since is kept, whatever ends this
    #                   call. One that still waits for its first start is
    #                   deleted, so never let two programs create with the same
    #                   key at once: when one gives up, the other loses the
    #                   sandbox too. Use #get_or_create to share one.
    def create(name = nil, size: nil, nested: nil, stop_after_seconds: nil, idle_timeout_seconds: nil, labels: nil,
               budget_micros: nil, outbound: nil, snapshot: nil, template: nil, template_digest: nil,
               queue_timeout_seconds: nil, wait: true, timeout: 300, idempotency_key: nil)
      request = Contract.create_request(name: name, size: size, nested: nested, stop_after_seconds: stop_after_seconds,
                                        idle_timeout_seconds: idle_timeout_seconds, labels: labels&.to_h,
                                        budget_micros: budget_micros, outbound: outbound, snapshot: snapshot, template: template,
                                        template_digest: template_digest, queue_timeout_seconds: queue_timeout_seconds)
      begin_new(request, wait, timeout, idempotency_key)
    end

    # Create a sandbox, run the block with it and delete it, whatever happens.
    # It takes the options of #create. With an +idempotency_key+ that was used
    # before, that is the sandbox of the first time.
    def with_sandbox(name = nil, **options)
      box = create(name, **options, wait: true)
      begin
        yield box
      ensure
        box.delete
      end
    end

    # Find the sandbox with this name, or create it, and return it with
    # whether this call created it:
    #
    #   box, created = api.get_or_create("web", size: "small")
    #
    # A sandbox that is there stays as it is, whatever its state, and the
    # options are not applied to it. It can be queued, paused or stopped, so
    # look at its state. If another program creates it first, you get that one.
    # The ID of a sandbox is not a name, and raises ArgumentError. Use #get.
    #
    # The options are those of #create. This also waits until a sandbox that
    # it created runs, unless +wait+ is false. But anyone who knows the name can
    # use it by then, so this never deletes it, whatever ends the wait. The
    # error then has the sandbox as +handle+ and names its ID. It can still
    # start, run and cost money until you stop or delete it.
    def get_or_create(name, wait: true, timeout: 300, idempotency_key: nil, labels: nil, **options)
      # The wait is separate, so that a sandbox is never lost with its answer.
      raise ArgumentError, "unknown keyword: :wait_seconds" if options.key?(:wait_seconds)

      request = Contract.create_request(name: name, labels: labels&.to_h, **options)
      box = find(name)
      return [box, false] if box

      key = idempotency_key || Client.new_idempotency_key
      begin
        box = @client.call(request, idempotency_key: key) { Sandbox.new(self, _1, "running") }
      rescue Error => e
        # A snapshot can have the name, too. Then there is still no sandbox.
        box = find(name) if e.code == "name_taken"
        raise unless box

        return [box, false]
      end
      check_run(box, key) if wait
      [wait ? kept(box, timeout) : box, true]
    end

    # Go on with a command that this or another program started. It takes a
    # SandboxJob#reference, as a Hash or as its JSON, or the IDs themselves:
    #
    #   job = api.reconnect(sandbox: "...", job: "...", after: cursor)
    #   job.stream { |chunk| print chunk.stdout }
    #
    # SandboxJob#stream then begins after +after+. This never runs the command
    # again.
    #
    # It reads only the command, so a key needs just the +result+ permission,
    # for the output too. The job has SandboxJob#sandbox_id and no
    # SandboxJob#sandbox. Read that with #get, which needs +status+.
    def reconnect(reference)
      sandbox, job, after = Wire.read_reference(reference).values_at(*Wire::REFERENCE)
      answer = Wire.job(read(Contract.result_request(sandbox, job), job: job), :sandbox)
      # From here on the ID in the answer, because a name can go to another
      # sandbox.
      SandboxJob.new(self, answer.sandbox, answer, after: after)
    end

    # Read a sandbox by its ID or name.
    def get(sandbox) = Sandbox.new(self, read(Contract.status_request(sandbox)))

    # Read one run of a sandbox, such as one that you started before your
    # program restarted.
    def get_run(run) = Sandbox.new(self, read_run(run))

    # Read the project's sandboxes, newest first. Choose one or more states,
    # or labels that all have to match. Deleted sandboxes are only listed when
    # you ask for that state.
    def list(state: nil, labels: nil)
      state &&= Array(state).join(",")
      label = labels && labels.map { |name, value| "#{name}:#{value}" }.join(",")
      boxes = []
      request = ->(cursor) { Contract.list_request(state: state, label: label, limit: Contract::MAX_PAGE, cursor: cursor) }
      # Sandbox#status keeps the whole answer, so this reads the JSON.
      pages(request) { |page| boxes.concat(page["sandboxes"].map { Sandbox.new(self, _1) }) }
      boxes
    end

    # Read the project and what this key may do in it ("actions").
    def project = read(Contract.project_info_request)

    # Read the project's credit, in millionths of a US dollar. "cap_micros" is
    # nil without a spending cap.
    def wallet = read(Contract.wallet_request)

    # List the project's snapshots.
    def snapshots = read(Contract.snapshots_request)["snapshots"]

    # Delete a snapshot. Sandboxes that started from it keep their disks. Its
    # name cannot be used again.
    def delete_snapshot(name, idempotency_key: nil)
      @client.call(Contract.delete_snapshot_request(name), idempotency_key: idempotency_key)
    end

    def read_run(run, wait_seconds: nil, remaining: nil) # :nodoc:
      read(Contract.run_request(run, wait_seconds: wait_seconds), run: run, remaining: remaining)
    end

    # The sandbox by its ID, for a wait that knows no run yet.
    def read_status(id, wait_seconds: nil, remaining: nil) # :nodoc:
      read(Contract.status_request(id, wait_seconds: wait_seconds), remaining: remaining)
    end

    # A command as a Contract::Job.
    def read_job(sandbox, job, wait_seconds: nil, remaining: nil) # :nodoc:
      Wire.job(read(Contract.result_request(sandbox, job, wait_seconds: wait_seconds), job: job, remaining: remaining))
    end

    # The same with only its output after +after+.
    def read_logs(sandbox, job, after, wait_seconds: nil, remaining: nil) # :nodoc:
      request = Contract.logs_request(sandbox, job, after: after, wait_seconds: wait_seconds)
      raw = read(request, job: job, remaining: remaining)
      # Wire.output knows what to do without a cursor.
      Wire.output(Wire.job({ **raw, "next" => raw["next"] || "" }), after)
    end

    # Give the block the JSON of every page of a list. +request+ makes the
    # request for the page at a cursor. A page can be short or empty and still
    # have more after it: only one without a cursor is the last. +older+ is the
    # field that an older Heaven has the cursor in.
    def pages(request, older = nil) # :nodoc:
      used = [nil]
      # Not loop, which would take a StopIteration of the block for its end.
      (1..).each do
        page = read(request.call(used.last))
        yield page
        cursor = page["next_cursor"] || (older && page[older])
        return if cursor.nil?
        # A cursor that was used before would read the same pages for ever.
        if !cursor.is_a?(String) || cursor.empty? || used.include?(cursor)
          raise Error.new("Heaven's answer does not say where the list goes on.", code: "no_answer")
        end

        used << cursor
      end
    end

    def read(request, run: nil, job: nil, remaining: nil) # :nodoc:
      # Part of a wait that has begun, so it outlasts a lost connection.
      @client.call(request, remaining: remaining, reconnect: remaining ? Client::RECONNECT : 0)
    rescue Error => e
      # Name what the read was about.
      e.run = run if run
      e.job = job if job
      raise
    end

    # Make a new sandbox and wait for it to run. If it does not, delete it.
    # Otherwise it could go on or start later, and cost money unnoticed. A
    # caller's own key can answer one that is in use, which is kept.
    def begin_new(request, wait, timeout, idempotency_key) # :nodoc:
      box = accept(request, wait, idempotency_key)
      return box unless wait

      unused = unused?(box, box, idempotency_key)
      begin
        # Once it was in use it stays so, whatever later answers say.
        done = box.follow(Wait.new(timeout)) { |seen| unused &&= unused?(seen, box, idempotency_key) }
      rescue KeyError
        # The answer does not say what the sandbox does, so it can be in use.
        unused = false if idempotency_key
        raise
      rescue SandboxFailed => e
        done = true if !unused || %w[deleted failed].include?(e.state)
        raise
      rescue SandboxTimeout => e
        raise unless unused

        raise SandboxTimeout.new(e.handle, "The sandbox did not start in time, so it was deleted. " \
                                           "Set a longer timeout, or use wait: false to keep it in the queue.")
      rescue Error => e
        e.handle ||= box unless unused
        raise
      ensure
        # Also when the thread is stopped, as Timeout.timeout does.
        abandon(box) if unused && !done
      end
      done
    end

    # Read until +current+ is no longer waiting. The block gets how long to
    # hold the answer and what is left.
    def poll(current, wait) # :nodoc:
      wait.handle = current
      while current.waiting?
        pause = wait.pause
        Clock.sleep(pause) if pause.positive?
        wait.last = Clock.now
        current = wait.handle = yield(wait.wait_seconds, wait.method(:remaining))
      end
      current
    end

    # Read a command's output after +after+ until it has ended and nothing is
    # left, and give the block each answer and whether it says anything new. A
    # lost answer is asked for again from the same place. Output that is
    # missing shows as +truncated+ in at least one answer, also when that
    # answer has no output.
    def output(job, after, wait) # :nodoc:
      wait.handle = job
      after = Wire.cursor(after)
      # How much output was read or came before.
      seen = Wire.position(after)
      short = false
      text = [Utf8.new, Utf8.new]
      loop do
        wait.remaining
        wait.last = Clock.now
        answer = read_logs(job.sandbox_id, job.id, after, wait_seconds: wait.wait_seconds, remaining: wait.method(:remaining))
        chunk = job.reread(answer, text)
        size = chunk.size
        ended = !chunk.waiting?
        moved = chunk.next != after
        after = chunk.next
        seen &&= seen + size
        total = answer.stdout_bytes.to_i + answer.stderr_bytes.to_i
        done = ended && (size.zero? || seen == total)
        chunk.conclude(text, !short && !seen.nil? && seen < total) if done
        lost = chunk.truncated && (moved || !short)
        short ||= chunk.truncated
        yield chunk, size.positive? || lost || !(chunk.stdout.empty? && chunk.stderr.empty?)
        return if done

        # Output often comes in many small pieces. An answer without any was
        # not held.
        gap = if ended || size > 64 * 1024 then 0
              elsif size.positive? then OUTPUT
              else POLL
              end
        pause = [gap - (Clock.now - wait.last), wait.remaining].min
        Clock.sleep(pause) if pause.positive?
      end
    end

    private

    # Wait for a new sandbox that others can have by now. It is never deleted.
    def kept(box, timeout)
      box.wait(timeout: timeout)
    rescue SandboxFailed
      raise # It ended, and the error says how.
    rescue Error => e
      e.handle ||= box
      raise e.exception("#{e.message} Sandbox #{box.id} was created and is kept, so it can still start, run and cost money. " \
                        "Read it again by its name or ID, and delete it if nobody needs it.")
    end

    # The answer to a create or fork names the run that it began. One that does
    # not is no success to wait for. Only a lookup can be too early for a run.
    # It is not known then what was made, so it stays, and +key+ finds it.
    def check_run(box, key)
      return unless runless?(box)

      error = Error.new("Heaven's answer does not say which run of sandbox #{box.id} to wait for. The sandbox can run and cost " \
                        "money. Send the same request again with idempotency key #{key} to find out. It is never made twice.",
                        code: "no_answer", idempotency_key: key, outcome_unknown: true)
      error.handle = box
      raise error
    end

    def runless?(box) = box.waiting? && box.run.nil?

    # The sandbox with this name, or nil if there is none.
    def find(name)
      box = get(name)
    rescue Error => e
      raise unless e.code == "not_found"
    else
      # Heaven reads a sandbox by its ID as well, also a deleted one.
      return box if box.name == name

      raise ArgumentError, "#{name.inspect} is the ID of sandbox #{box.name.inspect}, not a name. Read it with get. Nothing was created."
    end

    # Whether nobody can have used a new sandbox, so that it may be deleted.
    # Only the SDK knows a key that it made. A caller's own can answer the
    # sandbox of an earlier request, which has run unless it is still in the
    # run that +first+, the answer to the request, named.
    def unused?(box, first, idempotency_key)
      idempotency_key.nil? || (UNUSED.include?(box.state) && !first.run.nil? && [box.id, box.run] == [first.id, first.run])
    end

    # Send the request for a new sandbox. A caller that stops waiting, as
    # Timeout.timeout does, must not lose the ID of a sandbox that is being
    # made, so its answer gets 10 more seconds and the sandbox is deleted.
    # +wait+ says that the caller goes on to wait for it.
    def accept(request, wait, idempotency_key)
      key = idempotency_key || Client.new_idempotency_key
      answer = Queue.new
      sending = Thread.new do
        answer << [@client.call(request, idempotency_key: key) { Sandbox.new(self, _1, "running") }, nil]
      rescue Exception => e # rubocop:disable Lint/RescueException
        answer << [nil, e]
      end
      begin
        box, error = answer.pop
      rescue Exception # rubocop:disable Lint/RescueException
        # Only this wait ignores another interrupt, so it stays short.
        Thread.handle_interrupt(Object => :never) do
          box, = answer.pop(timeout: GRACE)
          sending.kill
        end
        abandon(box) if box && !(wait && runless?(box)) && unused?(box, box, idempotency_key)
        raise
      end
      raise error if error

      check_run(box, key) if wait
      box
    end

    def abandon(box)
      box.delete(wait: false)
    rescue Error
      raise Error.new("Sandbox #{box.id} did not start, and deleting it failed. It can still start and cost money, " \
                      "so delete it by that ID.", code: "cleanup_failed", run: box.run)
    end
  end

  # A sandbox as it was when it was read. Every change returns a new one.
  class Sandbox
    # The largest file that one request carries.
    FILE = 1024 * 1024
    # How long the request that starts a command may wait for its end, in
    # seconds. Most commands take one request. What takes longer is read by
    # its job ID, which no lost answer can repeat.
    FIRST = 1
    private_constant :FILE, :FIRST

    # The ID, which never changes. A deleted sandbox's name can be used again.
    attr_reader :id
    attr_reader :name
    # queued, starting, running, pausing, stopping, deleting, paused, stopped,
    # deleted or failed.
    attr_reader :state
    # A SandboxReason that says why it is in this state, if you did not ask
    # for that. While it runs, restarted_inside says that it restarted from
    # the inside, not_responding that its system does not respond, and
    # node_not_responding that the node it runs on does not answer. None of
    # them changes the state or the run.
    attr_reader :reason
    # The current or last run. Each create, start, resume or fork begins a new
    # one. nil for a sandbox that another program is just creating. #wait finds
    # its run.
    attr_reader :run
    attr_reader :labels
    # An RFC 3339 time.
    attr_reader :created_at
    # When it last restarted from the inside during this run, for example
    # with reboot, as an RFC 3339 time. Programs started before then have
    # ended, and its files are kept. The run and its charge go on. nil if it
    # has not, after a pause and resume, and from a Heaven that does not say.
    attr_reader :restarted_at
    # The whole answer of the API as a Hash, with the price, the times and the
    # size.
    attr_reader :status

    def initialize(api, status, goal = nil)
      @api = api
      @goal = goal
      @status = status
      answer = Wire.answer(Contract::Sandbox, status, :sandbox, :state)
      @id = answer.sandbox
      @name = answer.name
      @state = answer.state
      @reason = SandboxReason.from(answer.reason)
      @run = answer.run
      @labels = answer.labels
      @created_at = answer.created_at
      # The contract does not have this one yet.
      @restarted_at = status["restarted_at"]
    end

    def inspect = "#<#{self.class.name} id=#{id.inspect} name=#{name.inspect} state=#{state.inspect}>"

    def waiting? = Contract::SANDBOX_WAITING.include?(state) # :nodoc:

    # Wait until the change that returned this sandbox is done. Raises
    # SandboxFailed if it ended in another way, and SandboxTimeout after
    # +timeout+ seconds. Neither stops the work.
    def wait(timeout: 300) = follow(Wait.new(timeout))

    # Start a stopped sandbox from its files. A paused one is refused with
    # memory_saved unless you set +discard_memory+ to true, because its saved
    # programs would be lost. +idle_timeout_seconds+, +stop_after_seconds+ and
    # +queue_timeout_seconds+ are as for Sandboxes#create.
    def start(discard_memory: nil, idle_timeout_seconds: nil, stop_after_seconds: nil, queue_timeout_seconds: nil,
              wait: true, timeout: 300, idempotency_key: nil)
      request = Contract.start_request(id, discard_memory: discard_memory, idle_timeout_seconds: idle_timeout_seconds,
                                           stop_after_seconds: stop_after_seconds, queue_timeout_seconds: queue_timeout_seconds)
      change(request, "running", wait, timeout, idempotency_key)
    end

    # Stop the sandbox and keep its files. Its programs end, and so does the
    # charge.
    def stop(wait: true, timeout: 300, idempotency_key: nil)
      change(Contract.stop_request(id), "stopped", wait, timeout, idempotency_key)
    end

    # Keep the sandbox's memory, programs and files, and end the charge. A
    # nested sandbox can only stop.
    def pause(wait: true, timeout: 300, idempotency_key: nil)
      change(Contract.pause_request(id), "paused", wait, timeout, idempotency_key)
    end

    # Continue a paused sandbox where it left off. The options are as for
    # #start.
    def resume(idle_timeout_seconds: nil, stop_after_seconds: nil, queue_timeout_seconds: nil, wait: true,
               timeout: 300, idempotency_key: nil)
      request = Contract.resume_request(id, idle_timeout_seconds: idle_timeout_seconds, stop_after_seconds: stop_after_seconds,
                                            queue_timeout_seconds: queue_timeout_seconds)
      change(request, "running", wait, timeout, idempotency_key)
    end

    # Change this sandbox's labels, or when it pauses or stops by itself, at any
    # time. What you leave out stays as it is.
    # [idle_timeout_seconds] pauses it after this long without use. 0 is never.
    #                        It stays with the sandbox.
    # [stop_after_seconds] stops it this long after it started to run and keeps
    #                      its files. 0 removes the end time. It holds for one
    #                      run.
    # [labels] are the labels to change. A value sets that label and "" removes
    #          it.
    def update(idle_timeout_seconds: nil, stop_after_seconds: nil, labels: nil, idempotency_key: nil)
      request = Contract.update_request(id, idle_timeout_seconds: idle_timeout_seconds, stop_after_seconds: stop_after_seconds, labels: labels)
      @api.client.call(request, idempotency_key: idempotency_key) { Sandbox.new(@api, _1) }
    end

    # Start a new sandbox from the files of this stopped one, including any
    # credentials on its disk. Like Sandboxes#create, it leaves nothing behind
    # when it fails. It keeps this sandbox's +idle_timeout_seconds+ unless you
    # set another. +labels+ are all the labels of the copy, and {} gives it
    # none. Without them it has none either: a fork never copies the labels of
    # this sandbox by itself. With +copy_labels+ true the copy starts with the
    # labels this sandbox has when Heaven accepts the fork, and +labels+
    # changes them: a value sets that label and "" leaves it out. That needs
    # the status permission. A repeat with the same idempotency key gets the
    # same copy with the same labels, also after this sandbox's changed. What
    # Sandboxes#create says about such a key goes for a copy too. The labels of
    # this sandbox never change. A paused sandbox is refused with wrong_state:
    # stop it first.
    def fork(name = nil, idle_timeout_seconds: nil, stop_after_seconds: nil, labels: nil, copy_labels: false,
             queue_timeout_seconds: nil, wait: true, timeout: 300, idempotency_key: nil)
      request = Contract.fork_request(id, name: name, idle_timeout_seconds: idle_timeout_seconds,
                                          stop_after_seconds: stop_after_seconds, labels: labels&.to_h,
                                          copy_labels: copy_labels ? true : nil,
                                          queue_timeout_seconds: queue_timeout_seconds, source_run: run)
      @api.begin_new(request, wait, timeout, idempotency_key)
    end

    # Cancel this start while it is queued. A sandbox with a save keeps it.
    def cancel(idempotency_key: nil)
      @api.client.call(Contract.cancel_request(run), idempotency_key: idempotency_key) { Sandbox.new(@api, _1) }
    end

    # Delete the sandbox with its files, memory and command output. This cannot
    # be undone.
    def delete(wait: true, timeout: 300, idempotency_key: nil)
      limit = Wait.new(timeout)
      request = Contract.delete_request(id, wait_seconds: limit.first(wait))
      box = @api.client.call(request, idempotency_key: idempotency_key) { Sandbox.new(@api, _1, "deleted") }
      wait ? box.follow(limit) : box
    end

    # Give the disk of this stopped or paused sandbox a name, to start new
    # sandboxes from. It includes any credentials on the disk. This waits for
    # the save to be copied, for up to +timeout+ seconds.
    def snapshot(name, timeout: 300, idempotency_key: nil)
      limit = Wait.new(timeout)
      source = follow(limit)
      limit.handle = self
      remaining = limit.method(:remaining)
      key = idempotency_key || Heaven.new_idempotency_key
      unsure = false
      begin
        @api.client.call(Contract.snapshot_request(id, snapshot: name, source_run: source.run), idempotency_key: key,
                                                                                               remaining: remaining, unsure: unsure)
      rescue Error => e
        raise unless e.code == "snapshot_uploading"

        unsure = e.outcome_unknown?
        Clock.sleep([e.retry_after_seconds || 1, remaining.call].min)
        retry
      end
    end

    # Run a bash command as root and wait until it ends. Its exit code is in
    # the result, whatever it is.
    #
    #   job = box.exec("bundle exec rake", cwd: "/work/app", env: { "CI" => "1" },
    #                                      on_stdout: ->(text) { print text })
    #
    # [cwd] the folder to run in, /work unless you set it.
    # [env] adds environment variables.
    # [stdin] all that the command reads from its standard input, up to 1 MiB.
    #         A binary String is sent byte for byte. For more, or to answer
    #         the command while it runs, use +stdin_open+ instead.
    # [on_stdout, on_stderr] get the output as text while the command writes
    #                        it. The result has all of it as well. One that
    #                        raises ends the wait and leaves the command
    #                        running.
    #
    # [stdin_open] keeps the input open. It needs +wait+ false and no +stdin+.
    #              Send all of it with SandboxJob#write_stdin and end it with
    #              SandboxJob#close_stdin.
    # [stdin_timeout_seconds] makes Heaven cancel a command whose open input
    #                         gets nothing for this long, from 1 to 86400.
    #                         Its state is then cancelled, whatever its exit
    #                         code, so input that stops halfway never looks
    #                         complete. Without it the input stays open.
    #
    # [execution_timeout_seconds] makes Heaven cancel a command that still
    #                             runs this long after it started, from 1 to
    #                             86400, also when nobody waits for it. Its
    #                             state is then cancelled, with the reason
    #                             execution_timeout, whatever its exit code.
    #                             That can be 0, so a success has the state
    #                             finished as well.
    #
    # Without that the command has no time limit. +timeout+ only ends the wait,
    # and SandboxJob#cancel ends the command. A lost connection does not stop
    # it or run it twice. Set +wait+ to false to get the job as soon as the
    # command has started.
    def exec(command, cwd: nil, env: nil, stdin: nil, stdin_open: false, stdin_timeout_seconds: nil,
             execution_timeout_seconds: nil, on_stdout: nil, on_stderr: nil, wait: true, timeout: nil, idempotency_key: nil)
      if stdin_open && wait
        raise ArgumentError, "stdin_open needs wait: false. Then send the input with job.write_stdin and end it with job.close_stdin."
      end
      if stdin_open && !stdin.nil?
        raise ArgumentError, "Set either stdin, which is all of the input, or stdin_open. With stdin_open, send the first part with job.write_stdin."
      end
      raise ArgumentError, "stdin_timeout_seconds needs stdin_open: true." if stdin_timeout_seconds && !stdin_open

      live = !(on_stdout.nil? && on_stderr.nil?)
      if live && !wait
        raise ArgumentError, "on_stdout and on_stderr need the wait. With wait: false, read the output with job.stream."
      end

      key = Contract.id(idempotency_key || Heaven.new_idempotency_key)
      limit = Wait.new(timeout)
      given = stdin.nil? ? nil : Wire.input(String(stdin))
      request = Contract.exec_request(id, command: command, cwd: cwd, env: env&.to_h, **Wire.stdin(given),
                                          stdin_open: stdin_open ? true : nil, stdin_timeout_seconds: stdin_timeout_seconds,
                                          execution_timeout_seconds: execution_timeout_seconds,
                                          wait_seconds: limit.first(wait && !live, FIRST))
      begin
        answer = @api.client.call(request, idempotency_key: key) { Wire.job(_1) }
      rescue Error => e
        # The command has the key as its ID, if it started.
        e.job = key if e.outcome_unknown?
        raise
      end
      # The key of the caller can find a command that already has input.
      input = JobInput.new(@api, id, answer.job, idempotency_key.nil? ? 0 : nil) if stdin_open
      job = SandboxJob.new(@api, self, answer, input: input)
      return job unless wait

      live ? job.collect(limit, on_stdout, on_stderr).checked : job.finish(limit)
    end

    # Run one program with exactly these arguments, such as
    # <tt>["git", "commit", "-m", message]</tt>. Spaces, quotes, $ and * in
    # them mean nothing to bash. The options and the result are those of
    # #exec.
    def exec_argv(argv, **options) = exec(Wire.command_line(argv), **options)

    # Read and change files and folders. Returns SandboxFiles.
    def fs = SandboxFiles.new(@api, id)

    # Find the commands of this sandbox again. Returns SandboxJobs.
    def jobs = SandboxJobs.new(@api, self)

    # Read a command by its job ID. This never runs it again.
    def result(job) = SandboxJob.new(@api, self, @api.read_job(id, job))

    # Read only what a command printed after +after+, which is the +next+ of an
    # earlier read. One read can have less than everything, also after the
    # command has ended, and +truncated+ says that output is missing, also when
    # the read has none. SandboxJob#stream reads it all.
    def logs(job, after: nil) = SandboxJob.new(@api, self, @api.read_logs(id, job, Wire.cursor(after)))

    # Copy a file or a whole folder into the sandbox, of any size, and return
    # a SandboxCopy. +remote+ is its new path, and a relative one starts in
    # /work. Links and permissions are kept. Files of the same name are
    # replaced and others stay. Nothing changes until all of it has arrived.
    def upload(local, remote)
      Folder.upload(@api.client, id, File.path(local), remote)
    end

    # Copy a file or a whole folder out of the sandbox, of any size, and
    # return a SandboxCopy. +local+ is its new path. Links and permissions are
    # kept, and nothing is ever written outside +local+. Files of the same
    # name are replaced and others stay. Nothing changes until all of it has
    # arrived.
    def download(remote, local)
      Folder.download(@api.client, id, remote, File.path(local))
    end

    # Read a file of up to 1 MiB as a binary string.
    def read_file(path) = @api.client.call(Contract.download_request(id, path: path))

    # Write a file of up to 1 MiB and return its size in bytes. Its folder
    # must exist. #upload copies larger ones.
    def write_file(path, bytes, idempotency_key: nil)
      # Heaven refuses a larger one before it has read it all, so its answer
      # can be lost, and sending the file again would not help.
      if bytes.bytesize > FILE
        raise Error.new("write_file carries up to 1 MiB, and this file has #{bytes.bytesize} bytes. " \
                        "Save it on this computer and copy it with upload.", code: "too_large")
      end

      request = Contract.upload_request(id, path: path, content: bytes.b)
      @api.client.call(request, idempotency_key: idempotency_key) { Wire.answer(Contract::UploadResult, _1, :bytes).bytes }
    end

    # Send one step of a transfer yourself. #upload and #download do all of
    # them for you. Pass the "run" that the start step returned to every later
    # step. A chunk has up to 512 KiB. Commit with the SHA-256 digest of the
    # whole file.
    def transfer(step, run: nil, data: nil)
      raise ArgumentError, "A chunk has up to 512 KiB." if data && data.bytesize > 512 * 1024

      out = @api.client.call(Contract.transfer_request(id, transfer: step, run: run, data: data))
      out["data"] ? out.merge("data" => out["data"].unpack1("m0")) : out
    end

    # Read the size and time of the sandbox's save.
    def storage = @api.read(Contract.storage_request(id))

    # Get a web address for a port. Only people in the project can open it
    # unless you choose link or public. +url+ is for a browser. +origin+ is the
    # app's own address, for a program that sends the header Heaven-Api-Key.
    def preview(port, visibility: "private", expires_in_seconds: nil, idempotency_key: nil)
      request = Contract.preview_request(id, port: port, visibility: visibility, expires_in_seconds: expires_in_seconds)
      @api.client.call(request, idempotency_key: idempotency_key) { with_origin(_1) }
    end

    # List the sandbox's web previews.
    def previews = @api.read(Contract.previews_request(id))["previews"].map { |preview| with_origin(preview) }

    # Close a web preview, if +revision+ is still its current one.
    def withdraw(name, revision, idempotency_key: nil)
      request = Contract.withdraw_request(id, name: name, revision: revision)
      @api.client.call(request, idempotency_key: idempotency_key) { Wire.answer(Contract::WithdrawResult, _1, :withdrawn).withdrawn }
    end

    # Read the run until it is done. Without one, read the sandbox by its ID
    # until it has its first, and then that. The block gets every answer.
    def follow(limit) # :nodoc:
      known = run
      box = @api.poll(self, limit) do |wait_seconds, remaining|
        held = { wait_seconds: wait_seconds, remaining: remaining }
        seen = Sandbox.new(@api, known ? @api.read_run(known, **held) : @api.read_status(id, **held), @goal)
        known ||= seen.run
        yield seen if block_given?
        seen
      end
      # A sandbox that never started left nothing to delete.
      return box if [nil, box.state].include?(@goal) || (@goal == "deleted" && box.state == "failed")

      why = box.reason && " #{box.reason.message}"
      raise SandboxFailed.new(box, "Sandbox #{id} is #{box.state}, not #{@goal}.#{why}")
    end

    private

    def change(request, goal, wait, timeout, idempotency_key)
      box = @api.client.call(request, idempotency_key: idempotency_key) { Sandbox.new(@api, _1, goal) }
      wait ? box.wait(timeout: timeout) : box
    end

    # Cuts the app's own address out of url if the answer lacks it, as one of
    # an older Heaven does. The contract's type would refuse that answer.
    def with_origin(preview)
      return preview if preview["origin"] || !preview["url"]

      url = URI(preview["url"])
      host = preview["visibility"] == "private" ? URI.decode_www_form(url.query.to_s).to_h["host"] : url.host
      host ? preview.merge("origin" => "https://#{host}") : preview
    end
  end

  # A command as it was when it was read.
  class SandboxJob
    attr_reader :id
    # The ID of its sandbox, which never changes.
    attr_reader :sandbox_id
    # running, finished, cancelled (also when the sandbox was stopped) or
    # unknown, which means that Heaven lost the result. It never runs the
    # command again.
    attr_reader :state
    # A SandboxReason, if the exit code does not say why the command ended.
    # Its code is out_of_memory, sandbox_stopped, result_lost or
    # execution_timeout.
    attr_reader :reason
    # Set once the command has finished. A cancelled command can have one too,
    # such as 143 or even 0, so look at +state+ as well.
    attr_reader :exit_code
    # What the command printed, byte for byte.
    attr_reader :stdout_raw, :stderr_raw
    # True when some of the output is missing. Heaven keeps the first 2 MiB
    # and the last 6 MiB of a command. In a stream, output is missing within or
    # before this part, which can have no output itself.
    attr_reader :truncated
    # Pass it to Sandbox#logs, #stream or #reference to read only what comes
    # after this.
    attr_reader :next

    # +sandbox+ is the Sandbox, or its ID if only the command was read.
    # +answer+ is a Contract::Job.
    def initialize(api, sandbox, answer, text = nil, input: nil, after: nil) # :nodoc:
      @api = api
      @sandbox = sandbox
      @sandbox_id = sandbox.is_a?(Sandbox) ? sandbox.id : sandbox
      @after = after
      @id = answer.job
      @input = input || JobInput.new(api, sandbox_id, @id)
      @state = answer.state
      @reason = SandboxReason.from(answer.reason)
      @exit_code = answer.exit_code
      @stdout_raw, @stderr_raw = [answer.stdout, answer.stderr].map { Contract.decoded(_1, answer.encoding) }
      @truncated = answer.truncated
      @next = answer.next
      # What the command printed in all, where Heaven says it.
      @total = answer.stdout_bytes && answer.stderr_bytes && (answer.stdout_bytes + answer.stderr_bytes)
      # A read can end in the middle of a character. The decoders keep it.
      @text = text && [text[0].decode(@stdout_raw), text[1].decode(@stderr_raw)]
    end

    def inspect = "#<#{self.class.name} id=#{id.inspect} state=#{state.inspect} exit_code=#{exit_code.inspect}>"

    # The Sandbox that the command was started or read with. A job from
    # Sandboxes#reconnect has none and raises here. Read it with
    # <tt>api.get(job.sandbox_id)</tt>, which needs the +status+ permission.
    def sandbox
      return @sandbox if @sandbox.is_a?(Sandbox)

      raise Error.new("Only command #{id} was read, and not its sandbox. Read that with api.get(job.sandbox_id), which needs the " \
                      "status permission.", code: "invalid_request", job: id)
    end

    # The same command from a newer answer.
    def reread(answer, text = nil) = SandboxJob.new(@api, @sandbox, answer, text, input: @input, after: @after) # :nodoc:

    # What the command printed. Bytes that are not text are replaced. In a
    # stream, a character that is cut in two comes whole with the part that
    # ends it, so +next+ can be past bytes that no +stdout+ had yet. A program
    # that hands over to another one by +next+ uses +stdout_raw+.
    def stdout = @text ? @text[0] : text(stdout_raw)
    def stderr = @text ? @text[1] : text(stderr_raw)

    def waiting? = Contract::JOB_WAITING.include?(state) # :nodoc:

    def size = stdout_raw.bytesize + stderr_raw.bytesize # :nodoc:

    # Wait until the command ends. There is no time limit unless you set
    # +timeout+, in seconds. Ending the wait leaves the command running.
    def wait(timeout: nil) = finish(Wait.new(timeout))

    # Follow the output until the command ends. The block gets a SandboxJob
    # with only what is new. After a lost connection it goes on where it was,
    # and never back. Where output is missing, a part has +truncated+ true,
    # and that part can be empty.
    # Pass the +next+ of an earlier read to go on from there. A job from
    # Sandboxes#reconnect goes on after its reference, and one from
    # SandboxJobs#get after its +after+. Without a block it returns an
    # Enumerator.
    def stream(after: @after)
      return enum_for(:stream, after: after) unless block_given?

      @api.output(self, after, Wait.new(nil)) { |chunk, news| yield chunk if news }
      nil
    end

    # A small Hash that finds this command again, also from another program.
    # Save it as JSON and give it to Sandboxes#reconnect. +after+ is the +next+
    # of the last output that you have used. It has no key and no address, so
    # whoever reads it needs a key of the project.
    def reference(after: nil) = Wire.reference(sandbox_id, id, after)

    # Send +data+ to the standard input of a command that was started with
    # +stdin_open+, and return where the input then ends, in bytes from its
    # start. A String of any size goes, a binary one byte for byte.
    #
    # It waits while the command is slow to read. +timeout+ ends only that
    # wait, with SandboxTimeout. After any error that leaves the end open, call
    # it again with the same bytes: what has arrived never arrives twice. Until
    # then other bytes and #close_stdin are refused with +stdin_conflict+.
    # Threads that share the job write one after another.
    #
    # +at+ says where +data+ begins, in bytes from the start of the input. Only
    # a command that can have input already needs it, for its first write: one
    # that you found by its ID, or started with an +idempotency_key+ that was
    # used before. Without +at+ that raises +stdin_offset+, and nothing is
    # sent. Pass 0 and send the same input again from its start, or pass the
    # +offset+ of #stdin_status and send what comes after it. The command
    # skips what it has, so bytes before that offset must be the same ones.
    #
    # An empty String sends nothing. It tells Heaven that the input goes on,
    # for +stdin_timeout_seconds+, and returns how much the command has. With
    # +at+ it only says where the next write begins.
    #
    # Once the command takes no more, this raises +stdin_closed+. How much of
    # +data+ arrived is then not known. Let one program write at a time.
    def write_stdin(data, at: nil, timeout: nil) = @input.write(self, data, at, timeout)

    # End the input, so that the command reads its end, and return once it is
    # closed. Ending it twice changes nothing. To end the input of a command
    # that has some already, before you have written to it, pass its offset as
    # +at+. +timeout+ is as for #write_stdin.
    def close_stdin(at: nil, timeout: nil) = @input.close(self, at, timeout)

    # How much input the command has, as a SandboxStdin. This also tells Heaven
    # that the input goes on, and settles nothing about a write that did not
    # finish.
    def stdin_status(timeout: nil) = @input.status(self, timeout)

    # End the command and everything it started, and wait until it has ended.
    # What is left after 10 seconds is killed, or at once with +force+. A
    # command that had already ended keeps its result.
    def cancel(force: false, wait: true, timeout: 300)
      limit = Wait.new(timeout)
      request = Contract.cancel_job_request(sandbox_id, id, force: force, wait_seconds: limit.first(wait))
      job = @api.client.call(request) { reread(Wire.job(_1)) }
      wait ? job.poll(limit) : job
    end

    def poll(limit) # :nodoc:
      @api.poll(self, limit) do |wait_seconds, remaining|
        reread(@api.read_job(sandbox_id, id, wait_seconds: wait_seconds, remaining: remaining))
      end
    end

    # Wait for the end, and read a long output whole.
    def finish(limit) # :nodoc:
      job = poll(limit)
      (job.truncated ? job.whole(limit) : job).checked
    end

    # Read all output to the end of the command, and pass it on as it comes.
    def collect(limit, on_stdout = nil, on_stderr = nil) # :nodoc:
      chunks = []
      @api.output(self, nil, limit) do |chunk|
        chunks << chunk
        on_stdout.call(chunk.stdout) if on_stdout && !chunk.stdout.empty?
        on_stderr.call(chunk.stderr) if on_stderr && !chunk.stderr.empty?
      end
      chunks.last.joined(chunks)
    end

    # One answer has up to 1 MiB of a command's output. While its sandbox
    # runs, the logs have up to 8 MiB.
    def whole(limit) # :nodoc:
      every = collect(limit)
      every.size > size ? every : self
    rescue Error
      self # The result is known, and says that some output is missing.
    end

    def checked # :nodoc:
      return self if exit_code

      raise SandboxFailed.new(self, "Command #{id} has no exit code. #{reason&.message || "Its state is #{state}."}")
    end

    # The last part of a stream has the bytes that never became a character.
    # +lost+ says that less output came than there was.
    def conclude(text, lost) # :nodoc:
      @text = @text.zip(text).map { |shown, decoder| shown + decoder.rest }
      @truncated ||= lost
    end

    def joined(chunks) # :nodoc:
      job = dup
      job.instance_variable_set(:@stdout_raw, chunks.map(&:stdout_raw).join.b)
      job.instance_variable_set(:@stderr_raw, chunks.map(&:stderr_raw).join.b)
      # Less than the command printed is shortened, whatever a read said.
      short = chunks.any?(&:truncated) || (!@total.nil? && job.size < @total)
      job.instance_variable_set(:@truncated, short)
      job.instance_variable_set(:@text, nil)
      job
    end

    private

    def text(bytes) = bytes.dup.force_encoding("UTF-8").scrub
  end

  # Decodes UTF-8 that arrives in pieces. A character cut in two waits for
  # its end.
  class Utf8 # :nodoc:
    def initialize
      @held = "".b
    end

    def decode(bytes)
      data = @held + bytes.b
      cut = incomplete(data)
      @held = data.byteslice(data.bytesize - cut, cut)
      data.byteslice(0, data.bytesize - cut).force_encoding("UTF-8").scrub
    end

    # What is held when no more comes.
    def rest
      held = @held
      @held = "".b
      held.force_encoding("UTF-8").scrub
    end

    private

    # The number of bytes at the end that begin a character without ending it.
    def incomplete(data)
      (1..[3, data.bytesize].min).each do |back|
        byte = data.getbyte(data.bytesize - back)
        next if byte & 0xC0 == 0x80
        return 0 if byte < 0xC0

        length = if byte >= 0xF0 then 4
                 elsif byte >= 0xE0 then 3
                 else 2
                 end
        return length > back ? back : 0
      end
      0
    end
  end
end
