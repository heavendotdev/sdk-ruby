# frozen_string_literal: true

module Heaven
  # Why something is in a state that you did not ask for. Branch on +code+
  # and show +message+.
  SandboxReason = Data.define(:code, :message) do
    def self.from(reason) = reason && new(code: reason["code"], message: reason["message"]) # :nodoc:
  end

  # The wait ended first. Heaven carries on, so you can call +handle.wait+
  # again. +handle+ is the sandbox or command as it was last seen.
  class SandboxTimeout < Error
    attr_reader :handle

    def initialize(handle, message = "The wait ended before the work did. The work carries on. " \
                                     "Call wait on this error's handle to go on waiting.")
      @handle = handle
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

  # The sandboxes of the project that the key belongs to. Use Client#sandboxes.
  class Sandboxes
    SEGMENT = /\A[A-Za-z0-9_-]{1,64}\z/
    # The longest that Heaven holds an answer until there is news, in seconds.
    MAX_HOLD = 20
    POLL = 0.25
    private_constant :SEGMENT, :MAX_HOLD, :POLL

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
    def create(name = nil, size: nil, nested: nil, stop_after_seconds: nil, idle_timeout_seconds: nil, labels: nil,
               budget_micros: nil, outbound: nil, snapshot: nil, template: nil, template_digest: nil,
               wait: true, timeout: 300, idempotency_key: nil)
      begin_new("/v2/sandboxes", wait, timeout, idempotency_key,
                name: name, size: size, nested: nested, stop_after_seconds: stop_after_seconds,
                idle_timeout_seconds: idle_timeout_seconds, labels: labels, budget_micros: budget_micros,
                outbound: outbound, snapshot: snapshot, template: template, template_digest: template_digest)
    end

    # Create a sandbox, run the block with it and delete it, whatever happens.
    # It takes the options of #create.
    def with_sandbox(name = nil, **options)
      box = create(name, **options, wait: true)
      begin
        yield box
      ensure
        box.delete
      end
    end

    # Read a sandbox by its ID or name.
    def get(sandbox) = Sandbox.new(self, read(sandbox_path(sandbox)))

    # Read one run of a sandbox, such as one that you started before your
    # program restarted.
    def get_run(run) = Sandbox.new(self, read_run(run))

    # Read the project's sandboxes, newest first. Choose one or more states,
    # or labels that all have to match. Deleted sandboxes are only listed when
    # you ask for that state.
    def list(state: nil, labels: nil)
      query = { state: state && Array(state).join(","), limit: 200,
                label: labels && labels.map { |name, value| "#{name}:#{value}" }.join(",") }
      boxes = []
      loop do
        page = read("/v2/sandboxes", **query)
        boxes.concat(page["sandboxes"].map { Sandbox.new(self, _1) })
        query[:cursor] = page["next_cursor"] or return boxes
      end
    end

    # Read the project and what this key may do in it ("actions").
    def project = read("/v2/project")

    # Read the project's credit, in millionths of a US dollar. "cap_micros" is
    # nil without a spending cap.
    def wallet = read("/v2/project/wallet")

    # List the project's snapshots.
    def snapshots = read("/v2/snapshots")["snapshots"]

    # Delete a snapshot. Sandboxes that started from it keep their disks. Its
    # name cannot be used again.
    def delete_snapshot(name, idempotency_key: nil)
      @client.request("DELETE", "/v2/snapshots/#{segment(name)}", idempotency_key: idempotency_key)
    end

    # One part of a path. A value that could change the address is refused
    # before anything is sent.
    def segment(value) # :nodoc:
      return value if value.is_a?(String) && SEGMENT.match?(value)

      raise ArgumentError, "#{value.inspect} is not 1 to 64 letters, digits, dashes or underscores. Nothing was sent."
    end

    def sandbox_path(sandbox, *tail) = "/v2/sandboxes/#{segment(sandbox)}#{tail.map { "/#{_1}" }.join}" # :nodoc:

    def job_path(sandbox, job, *tail) = sandbox_path(sandbox, "jobs", segment(job), *tail) # :nodoc:

    def read_run(run, **options) = read("/v2/runs/#{segment(run)}", run: run, **options) # :nodoc:

    def read(path, run: nil, job: nil, hold: 0, remaining: nil, **query) # :nodoc:
      query[:wait_seconds] = hold if hold.positive?
      @client.request("GET", path, query: query, hold: hold, remaining: remaining)
    rescue Error => e
      # Name what the read was about.
      e.run = run if run
      e.job = job if job
      raise
    end

    def post(path, idempotency_key, **fields) # :nodoc:
      @client.request("POST", path, body: fields.compact, idempotency_key: idempotency_key)
    end

    # Make a new sandbox and wait for it to run. If it does not, delete it.
    # Otherwise it could go on or start later, and cost money unnoticed.
    def begin_new(path, wait, timeout, idempotency_key, **fields) # :nodoc:
      box = Sandbox.new(self, post(path, idempotency_key, **fields), "running")
      return box unless wait

      # A request that repeats an earlier key can answer a sandbox with work in it.
      unused = idempotency_key.nil? || box.waiting?
      begin
        done = box.wait(timeout: timeout)
      rescue SandboxFailed => e
        done = true if !unused || %w[deleted failed].include?(e.state)
        raise
      rescue SandboxTimeout => e
        raise SandboxTimeout.new(e.handle, "The sandbox did not start in time, so it was deleted. " \
                                           "Set a longer timeout, or use wait: false to keep it in the queue.")
      ensure
        # Also when the thread is stopped, as Timeout.timeout does.
        abandon(box) if unused && !done
      end
      done
    end

    # Whole seconds for Heaven to hold an answer that must arrive a second
    # before the wait ends.
    def hold(remaining) = [[MAX_HOLD, remaining - 1].min.floor, 0].max # :nodoc:

    # Read until +current+ is no longer waiting. A read that Heaven holds goes
    # at once, but no sooner than a poll after the read before it, which began
    # at +last+. The block gets how long to hold the answer and what is left.
    def poll(current, timeout, last = -Float::INFINITY) # :nodoc:
      deadline = Clock.now + (timeout || Float::INFINITY)
      remaining = lambda do
        left = deadline - Clock.now
        raise SandboxTimeout, current if left <= 0

        left
      end
      while current.waiting?
        pause = hold(remaining.call).positive? ? POLL - (Clock.now - last) : POLL
        Clock.sleep([pause, remaining.call].min) if pause.positive?
        last = Clock.now
        current = yield(hold(remaining.call), remaining)
      end
      current
    end

    private

    def abandon(box)
      box.delete(wait: false)
    rescue Error
      raise Error.new("Sandbox #{box.id} did not start, and deleting it failed. It can still start and cost money, " \
                      "so delete it by that ID.", code: "cleanup_failed", run: box.run)
    end
  end

  # A sandbox as it was when it was read. Every change returns a new one.
  class Sandbox
    # States that Heaven itself is about to change.
    WAITING = %w[queued starting pausing stopping deleting].freeze
    private_constant :WAITING

    # The ID, which never changes. A deleted sandbox's name can be used again.
    attr_reader :id
    attr_reader :name
    # queued, starting, running, pausing, stopping, deleting, paused, stopped,
    # deleted or failed.
    attr_reader :state
    # A SandboxReason that says why it is in this state, if you did not ask
    # for that.
    attr_reader :reason
    # The current or last run. Each create, start, resume or fork begins a new
    # one.
    attr_reader :run
    attr_reader :labels
    # An RFC 3339 time.
    attr_reader :created_at
    # The whole answer of the API as a Hash, with the price, the times and the
    # size.
    attr_reader :status

    def initialize(api, status, goal = nil)
      @api = api
      @goal = goal
      @status = status
      @id = status.fetch("sandbox")
      @name = status["name"]
      @state = status.fetch("state")
      @reason = SandboxReason.from(status["reason"])
      @run = status["run"]
      @labels = status["labels"]
      @created_at = status["created_at"]
    end

    def inspect = "#<#{self.class.name} id=#{id.inspect} name=#{name.inspect} state=#{state.inspect}>"

    def waiting? = WAITING.include?(state) # :nodoc:

    # Wait until the change that returned this sandbox is done. Raises
    # SandboxFailed if it ended in another way, and SandboxTimeout after
    # +timeout+ seconds. Neither stops the work.
    def wait(timeout: 300) = follow(timeout)

    # Start a stopped sandbox from its files. A paused one is refused with
    # memory_saved unless you set +discard_memory+ to true, because its saved
    # programs would be lost.
    def start(discard_memory: nil, stop_after_seconds: nil, wait: true, timeout: 300, idempotency_key: nil)
      change("start", "running", wait, timeout, idempotency_key,
             discard_memory: discard_memory, stop_after_seconds: stop_after_seconds)
    end

    # Stop the sandbox and keep its files. Its programs end, and so does the
    # charge.
    def stop(wait: true, timeout: 300, idempotency_key: nil)
      change("stop", "stopped", wait, timeout, idempotency_key)
    end

    # Keep the sandbox's memory, programs and files, and end the charge. A
    # nested sandbox can only stop.
    def pause(wait: true, timeout: 300, idempotency_key: nil)
      change("pause", "paused", wait, timeout, idempotency_key)
    end

    # Continue a paused sandbox where it left off.
    def resume(stop_after_seconds: nil, wait: true, timeout: 300, idempotency_key: nil)
      change("resume", "running", wait, timeout, idempotency_key, stop_after_seconds: stop_after_seconds)
    end

    # Change when this sandbox pauses or stops by itself, at any time. What you
    # leave out stays as it is.
    # [idle_timeout_seconds] pauses it after this long without use. 0 is never.
    #                        It stays with the sandbox.
    # [stop_after_seconds] stops it this long after it started to run and keeps
    #                      its files. 0 removes the end time. It holds for one
    #                      run.
    def update(idle_timeout_seconds: nil, stop_after_seconds: nil, idempotency_key: nil)
      fields = { idle_timeout_seconds: idle_timeout_seconds, stop_after_seconds: stop_after_seconds }.compact
      Sandbox.new(@api, @api.client.request("PATCH", @api.sandbox_path(id), body: fields, idempotency_key: idempotency_key))
    end

    # Start a new sandbox from the files of this stopped one, including any
    # credentials on its disk. Like Sandboxes#create, it leaves nothing behind
    # when it fails.
    def fork(name = nil, stop_after_seconds: nil, wait: true, timeout: 300, idempotency_key: nil)
      @api.begin_new(@api.sandbox_path(id, "fork"), wait, timeout, idempotency_key,
                     name: name, stop_after_seconds: stop_after_seconds, source_run: run)
    end

    # Cancel this start while it is queued. A sandbox with a save keeps it.
    def cancel(idempotency_key: nil)
      Sandbox.new(@api, @api.post("/v2/runs/#{@api.segment(run)}/cancel", idempotency_key))
    end

    # Delete the sandbox with its files, memory and command output. This cannot
    # be undone.
    def delete(wait: true, timeout: 300, idempotency_key: nil)
      hold = wait ? @api.hold(timeout || Float::INFINITY) : 0
      sent = Clock.now
      status = @api.client.request("DELETE", @api.sandbox_path(id), idempotency_key: idempotency_key, hold: hold,
                                   query: { wait_seconds: hold.positive? ? hold : nil })
      box = Sandbox.new(@api, status, "deleted")
      wait ? box.follow(timeout && (sent + timeout - Clock.now), sent) : box
    end

    # Give the disk of this stopped or paused sandbox a name, to start new
    # sandboxes from. It includes any credentials on the disk. This waits for
    # the save to be copied, for up to +timeout+ seconds.
    def snapshot(name, timeout: 300, idempotency_key: nil)
      deadline = Clock.now + timeout
      source = wait(timeout: timeout)
      remaining = lambda do
        left = deadline - Clock.now
        raise SandboxTimeout, self if left <= 0

        left
      end
      key = idempotency_key || Heaven.new_idempotency_key
      begin
        @api.client.request("POST", @api.sandbox_path(id, "snapshots"), idempotency_key: key, remaining: remaining,
                            body: { snapshot: name, source_run: source.run })
      rescue Error => e
        raise unless e.code == "snapshot_uploading"

        Clock.sleep([e.retry_after_seconds || 1, remaining.call].min)
        retry
      end
    end

    # Run a shell command as root and wait until it ends. Its exit code is in
    # the result, whatever it is. The command has no time limit. +timeout+
    # only ends the wait. Set +wait+ to false to get the job as soon as the
    # command has started.
    def exec(command, wait: true, timeout: nil, idempotency_key: nil)
      key = @api.segment(idempotency_key || Heaven.new_idempotency_key)
      hold = wait ? @api.hold(timeout || Float::INFINITY) : 0
      sent = Clock.now
      status = @api.client.request("POST", @api.sandbox_path(id, "exec"), idempotency_key: key, hold: hold,
                                   body: { command: command, wait_seconds: hold.positive? ? hold : nil }.compact)
      job = SandboxJob.new(@api, self, status)
      wait ? job.follow(timeout && (sent + timeout - Clock.now), sent) : job
    end

    # Read a command by its job ID. This never runs it again.
    def result(job) = SandboxJob.new(@api, self, @api.read(@api.job_path(id, job), job: job))

    # Read only what a command printed after +after+, which is the +next+ of an
    # earlier read. One read can have less than everything, also after the
    # command has ended. SandboxJob#stream reads it all.
    def logs(job, after: nil)
      SandboxJob.new(@api, self, @api.read(@api.job_path(id, job, "logs"), job: job, after: after))
    end

    # Read a file of up to 1 MiB as a binary string.
    def read_file(path) = @api.client.request("GET", @api.sandbox_path(id, "files"), query: { path: path })

    # Write a file of up to 1 MiB and return its size in bytes.
    def write_file(path, bytes, idempotency_key: nil)
      @api.client.request("POST", @api.sandbox_path(id, "files"), query: { path: path }, content: bytes.b,
                          idempotency_key: idempotency_key).fetch("bytes")
    end

    # Send one step of a transfer under /work. Pass the "run" that the start
    # step returned to every later step. A chunk has up to 512 KiB. Commit with
    # the SHA-256 digest of the whole file.
    def transfer(step, run: nil, data: nil)
      raise ArgumentError, "A chunk has up to 512 KiB." if data && data.bytesize > 512 * 1024

      out = @api.post(@api.sandbox_path(id, "transfer"), nil, transfer: step, run: run, data: data && [data].pack("m0"))
      out.key?("data") ? out.merge("data" => out["data"].unpack1("m0")) : out
    end

    # Read the size and time of the sandbox's save.
    def storage = @api.read(@api.sandbox_path(id, "storage"))

    # Get a web address for a port. Only people in the project can open it
    # unless you choose link or public. +url+ is for a browser. +origin+ is the
    # app's own address, for a program that sends the header Heaven-Api-Key.
    def preview(port, visibility: "private", expires_in_seconds: nil, idempotency_key: nil)
      with_origin(@api.post(@api.sandbox_path(id, "previews"), idempotency_key, port: port, visibility: visibility,
                                                                                 expires_in_seconds: expires_in_seconds))
    end

    # List the sandbox's web previews.
    def previews = @api.read(@api.sandbox_path(id, "previews"))["previews"].map { |preview| with_origin(preview) }

    # Close a web preview, if +revision+ is still its current one.
    def withdraw(name, revision, idempotency_key: nil)
      @api.post(@api.sandbox_path(id, "previews", "withdraw"), idempotency_key, name: name, revision: revision)
          .fetch("withdrawn")
    end

    def follow(timeout, *last) # :nodoc:
      box = @api.poll(self, timeout, *last) do |hold, remaining|
        Sandbox.new(@api, @api.read_run(run, hold: hold, remaining: remaining), @goal)
      end
      # A sandbox that never started left nothing to delete.
      return box if [nil, box.state].include?(@goal) || (@goal == "deleted" && box.state == "failed")

      why = box.reason && " #{box.reason.message}"
      raise SandboxFailed.new(box, "Sandbox #{id} is #{box.state}, not #{@goal}.#{why}")
    end

    private

    def change(action, goal, wait, timeout, idempotency_key, **fields)
      box = Sandbox.new(@api, @api.post(@api.sandbox_path(id, action), idempotency_key, **fields), goal)
      wait ? box.wait(timeout: timeout) : box
    end

    # Cuts the app's own address out of url if the answer lacks it.
    def with_origin(preview)
      return preview if preview["origin"] || !preview["url"]

      url = URI(preview["url"])
      host = preview["visibility"] == "private" ? URI.decode_www_form(url.query.to_s).to_h["host"] : url.host
      host ? preview.merge("origin" => "https://#{host}") : preview
    end
  end

  # A command as it was when it was read.
  class SandboxJob
    attr_reader :sandbox, :id
    # running, finished, cancelled or unknown, which means that Heaven lost the
    # result. It never runs the command again.
    attr_reader :state
    # A SandboxReason, if there is more to say about the state.
    attr_reader :reason
    # Set once the command has finished.
    attr_reader :exit_code
    # What the command printed, byte for byte.
    attr_reader :stdout_raw, :stderr_raw
    # True when the output was too long to keep. Its middle is missing.
    attr_reader :truncated
    # Pass it to Sandbox#logs or #stream to read only what comes after this.
    attr_reader :next

    def initialize(api, sandbox, status)
      @api = api
      @sandbox = sandbox
      @id = status.fetch("job")
      @state = status.fetch("state")
      @reason = SandboxReason.from(status["reason"])
      @exit_code = status["exit_code"]
      @stdout_raw, @stderr_raw = %w[stdout stderr].map do |name|
        status["encoding"] == "base64" ? status[name].unpack1("m0") : status[name].b
      end
      @truncated = status["truncated"]
      @next = status["next"]
    end

    def inspect = "#<#{self.class.name} id=#{id.inspect} state=#{state.inspect} exit_code=#{exit_code.inspect}>"

    # What the command printed. Bytes that are not text are replaced.
    def stdout = text(stdout_raw)
    def stderr = text(stderr_raw)

    def waiting? = state == "running" # :nodoc:

    # Wait until the command ends. There is no time limit unless you set
    # +timeout+, in seconds. Ending the wait leaves the command running.
    def wait(timeout: nil) = follow(timeout)

    # Follow the output until the command ends. The block gets a SandboxJob
    # with only what is new. Pass the +next+ of an earlier read to go on from
    # there. Without a block it returns an Enumerator.
    def stream(after: nil)
      return enum_for(:stream, after: after) unless block_given?

      loop do
        chunk = sandbox.logs(id, after: after)
        empty = chunk.stdout_raw.empty? && chunk.stderr_raw.empty?
        yield chunk unless empty
        # A command that has ended can have more output than one answer holds.
        return if empty && !chunk.waiting?

        after = chunk.next
        Clock.sleep(0.25) if chunk.waiting?
      end
    end

    def follow(timeout, *last) # :nodoc:
      job = @api.poll(self, timeout, *last) do |hold, remaining|
        SandboxJob.new(@api, sandbox, @api.read(@api.job_path(sandbox.id, id), job: id, hold: hold, remaining: remaining))
      end
      return job if job.exit_code

      raise SandboxFailed.new(job, "Command #{id} has no exit code. #{job.reason&.message || "Its state is #{job.state}."}")
    end

    private

    def text(bytes) = bytes.dup.force_encoding("UTF-8").scrub
  end
end
