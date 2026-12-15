# frozen_string_literal: true

require "base64"

module Heaven
  # Local wait expired. Resume with +handle.wait+ or reconnect by ID.
  class SandboxTimeout < Error
    attr_reader :handle

    def initialize(handle)
      @handle = handle
      super("The wait expired. The server operation was left alone.", kind: "timeout")
    end
  end

  # A lifecycle change finished without the end it asked for. +handle+ is the
  # last snapshot, +operation_id+ the ticket and +body+ the status as sent.
  class SandboxFailed < Error
    attr_reader :handle

    def initialize(message, handle:, operation_id:)
      @handle = handle
      super(message, kind: "sandbox_failed", operation_id: operation_id, body: handle.status)
    end
  end

  # The project selected by the API key, accessed through Client#sandboxes.
  class Sandboxes
    # A sandbox name or ID, a ticket or a job ID, as it appears in a path.
    SEGMENT = /\A[A-Za-z0-9_-]{1,64}\z/

    def initialize(client)
      @client = client
    end

    # List named disk saves and expiration times in Unix nanoseconds.
    def snapshots
      get("/v1/snapshots").fetch("snapshots")
    end

    # Delete a snapshot. Its name stays reserved.
    def delete_snapshot(name, request_id: nil)
      discard("/v1/snapshots/#{segment(name)}", request_id).fetch("snapshots").fetch(0)
    end

    # Create and wait for running. Set +wait+ to false to return after acceptance.
    def create(name = nil, budget_micros: nil, size: nil, idle_seconds: nil, on_idle: nil, outbound: nil, snapshot: nil, seconds: nil, nested: nil, template: nil, template_digest: nil,
               wait: true, timeout: 60, request_id: nil)
      data = post("/v1/sandboxes", request_id, budget_micros: budget_micros, name: name, size: size, seconds: seconds, idle_seconds: idle_seconds, on_idle: on_idle, outbound: outbound, snapshot: snapshot,
                  nested: nested, template: template, template_digest: template_digest)
      box = Sandbox.new(self, data, Sandbox::RUNNING)
      wait ? box.wait(timeout: timeout) : box
    end

    # Create a temporary sandbox and destroy it when the block ends.
    def with_sandbox(name = nil, **options)
      box = create(name, **options, wait: true)
      yield box
    ensure
      box&.destroy
    end

    # Reconnect by name or stable ID.
    def connect(sandbox)
      Sandbox.new(self, get(sandbox_path(sandbox)))
    end

    # Reconnect to a lifecycle operation by ticket.
    def ticket(ticket)
      Sandbox.new(self, ticket_status(ticket))
    end

    # Read the project's sandbox snapshots.
    def list
      Array(get("/v1/sandboxes")["sandboxes"]).map { |data| Sandbox.new(self, data) }
    end

    # Read the project, role and actions selected by this key.
    def project = @client.request("GET", "/v1/project/").data

    # Read project balances in microdollars.
    def wallet = get("/v1/project/wallet")

    # The value itself when it is safe as one path segment. Raises
    # ArgumentError before anything is sent otherwise.
    def segment(value) # :nodoc:
      return value if value.is_a?(String) && SEGMENT.match?(value)

      raise ArgumentError, "#{value.inspect} is not a sandbox name, ID, ticket or job: " \
                           "1 to 64 ASCII letters, digits, dashes or underscores."
    end

    def sandbox_path(sandbox, *tail) = "/v1/sandboxes/#{segment(sandbox)}#{tail.map { "/#{_1}" }.join}" # :nodoc:

    def job_path(sandbox, job, *tail) = sandbox_path(sandbox, "jobs", segment(job), *tail) # :nodoc:

    def ticket_path(ticket, *tail) = "/v1/sandbox-tickets/#{segment(ticket)}#{tail.map { "/#{_1}" }.join}" # :nodoc:

    def ticket_status(ticket, timeout = nil) # :nodoc:
      get(ticket_path(ticket), operation: ticket, timeout: timeout)
    end

    def get(path, operation: nil, timeout: nil, **query) # :nodoc:
      @client.request("GET", path, query: query.compact, timeout: timeout).data
    rescue Error => e
      e.operation_id ||= operation
      raise
    end

    def post(path, request_id, **fields) # :nodoc:
      @client.request("POST", path, body: fields.compact, request_id: request_id || Heaven.new_request_id).data
    end

    def discard(path, request_id) # :nodoc:
      @client.request("DELETE", path, request_id: request_id || Heaven.new_request_id).data
    end

    def upload(id, path, bytes, request_id) # :nodoc:
      @client.request("POST", sandbox_path(id, "files"), query: { path: path },
                      content: bytes.b, request_id: request_id || Heaven.new_request_id).data.fetch("bytes")
    end

    def poll(current, timeout) # :nodoc:
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      while current.pending
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise SandboxTimeout, current if remaining <= 0

        sleep [0.25, remaining].min
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise SandboxTimeout, current if remaining <= 0

        current = yield remaining
      end
      current
    end
  end

  # A sandbox snapshot. Each operation returns a new snapshot.
  # List entries expose an RFC 3339 creation time in +created_at+, or +nil+ if absent.
  # +persistence+ is "files" or "memory" for a stopped or suspended sandbox, or +nil+.
  class Sandbox
    # The end each lifecycle change waits for.
    RUNNING = { "phase" => "running" }.freeze
    STOPPED = { "phase" => "closed", "outcome" => "suspended", "persistence" => "files" }.freeze
    SUSPENDED = { "phase" => "closed", "outcome" => "suspended", "persistence" => "memory" }.freeze
    DESTROYED = { "phase" => "closed", "outcome" => "destroyed" }.freeze

    attr_reader :id, :status, :ticket, :phase, :pending, :created_at, :persistence

    def initialize(api, status, expected = nil)
      @api = api
      @status = status
      @expected = expected
      @id = status.fetch("sandbox")
      @created_at = status["created_at"]
      @ticket = status["ticket"]
      @phase = status.fetch("phase")
      @pending = status.fetch("pending", false)
      @persistence = status["persistence"]
    end

    # Poll the ticket for up to +timeout+ seconds without cancelling on timeout.
    # Only reads the ticket. A finished change without its expected end raises
    # SandboxFailed.
    def wait(timeout: 60)
      box = @api.poll(self, timeout) do |remaining|
        Sandbox.new(@api, @api.ticket_status(ticket, remaining), @expected)
      end
      return box if @expected.nil? || @expected.all? { |field, value| box.status[field] == value }

      got = @expected.keys.map { |field| "#{field} #{box.status[field] || 'missing'}" }.join(", ")
      want = @expected.map { |field, value| "#{field} #{value}" }.join(", ")
      reason = box.status["reason"] ? " (#{box.status['reason']})" : ""
      raise SandboxFailed.new("Sandbox #{box.id} ticket #{ticket} ended with #{got}, " \
                              "expected #{want}#{reason}.", handle: box, operation_id: ticket)
    end

    # Request cancellation of this queued ticket.
    def cancel(request_id: nil)
      Sandbox.new(@api, @api.post(@api.ticket_path(ticket, "cancel"), request_id))
    end

    # Stop and keep the files. The wait requires persistence "files".
    def stop(wait: true, timeout: 60, request_id: nil)
      change("stop", STOPPED, wait, timeout, request_id)
    end

    # Name the verified disk save, including any credentials stored on disk.
    def snapshot(name, request_id: nil)
      data = @api.post(@api.sandbox_path(id, "snapshots"), request_id, snapshot: name,
                       source_ticket: ticket.to_s.empty? ? nil : ticket)
      data.fetch("snapshots").fetch(0)
    end

    # Start an independent copy of this stopped disk, including saved credentials.
    def fork(name: nil, seconds: nil, wait: true, timeout: 60, request_id: nil)
      change("fork", RUNNING, wait, timeout, request_id, name: name, seconds: seconds,
             source_ticket: ticket.to_s.empty? ? nil : ticket)
    end

    # Start a stopped sandbox with the original size and an optional lifetime.
    def start(size: nil, seconds: nil, wait: true, timeout: 60, request_id: nil)
      change("start", RUNNING, wait, timeout, request_id, size: size, seconds: seconds)
    end

    # Suspend with a memory checkpoint. The wait requires persistence "memory".
    def suspend(wait: true, timeout: 60, request_id: nil)
      change("suspend", SUSPENDED, wait, timeout, request_id)
    end

    # Resume the sandbox with the original size and an optional lifetime.
    def resume(size: nil, seconds: nil, wait: true, timeout: 60, request_id: nil)
      change("resume", RUNNING, wait, timeout, request_id, size: size, seconds: seconds)
    end

    # Permanently delete this sandbox.
    def delete(wait: true, timeout: 60, request_id: nil)
      settle(@api.discard(@api.sandbox_path(id), request_id), DESTROYED, wait, timeout)
    end

    # Permanently delete this sandbox, as #delete.
    def destroy(**options) = delete(**options)

    # Run a command. Set +wait+ to false to return the job after acceptance.
    def exec(command, wait: true, timeout: 60, request_id: nil)
      key = @api.segment(request_id || Heaven.new_request_id)
      data = @api.post(@api.sandbox_path(id, "exec"), key, command: command, job: key)
      job = SandboxJob.new(@api, self, data)
      wait ? job.wait(timeout: timeout) : job
    end

    # Read a command result without running it again.
    def result(job)
      SandboxJob.new(@api, self, @api.get(@api.job_path(id, job), operation: job))
    end

    # Read a chunk of bytes. Continue at the returned next offset while pending.
    def logs(job, offset: 0)
      data = @api.get(@api.job_path(id, job, "logs"), operation: job, offset: offset)
      data.merge("output" => Base64.strict_decode64(data["output"].to_s))
    end

    # Send one transfer step. Keep the ticket from start. Send at most 512 KiB
    # per chunk and commit with the completed file's SHA-256 digest.
    def transfer(step, ticket: nil, data: nil)
      raise ArgumentError, "Transfer chunk exceeds 512 KiB" if data && data.bytesize > 512 * 1024

      out = @api.post(@api.sandbox_path(id, "transfer"), nil, transfer: step, ticket: ticket,
                      data: data && Base64.strict_encode64(data))
      out.key?("data") ? out.merge("data" => Base64.strict_decode64(out["data"])) : out
    end

    # Read the guest file as a binary string.
    def read_file(path) = @api.get(@api.sandbox_path(id, "files"), path: path)

    # Upload a binary string and return the byte count.
    def write_file(path, bytes, request_id: nil) = @api.upload(id, path, bytes, request_id)

    # Inspect storage charges and expiry for a saved sandbox.
    def storage(save: nil)
      @api.get(@api.sandbox_path(id, "storage"), save: save)
    end

    # Quote an extension in seconds without applying it.
    def quote(seconds)
      @api.post(@api.sandbox_path(id, "storage", "quote"), nil, seconds: seconds)
    end

    # Apply a reviewed storage quote by ID.
    def extend_storage(quote, request_id: nil)
      @api.post(@api.sandbox_path(id, "storage", "extend"), request_id, quote: quote)
    end

    # Publish a private preview by default. Choose link with expires_in or public to share.
    def preview(port, visibility: "private", expires_in: nil, request_id: nil)
      @api.post(@api.sandbox_path(id, "previews"), request_id, port: port, visibility: visibility,
                                                                expires_in: expires_in)
    end

    # List active previews.
    def previews = Array(@api.get(@api.sandbox_path(id, "previews"))["previews"])

    # Withdraw this preview if its revision matches.
    def withdraw(name, revision, request_id: nil)
      @api.post(@api.sandbox_path(id, "previews", "withdraw"), request_id, name: name, revision: revision)
          .fetch("withdrawn")
    end

    private

    def change(action, expected, wait, timeout, request_id, **fields)
      settle(@api.post(@api.sandbox_path(id, action), request_id, **fields), expected, wait, timeout)
    end

    def settle(data, expected, wait, timeout)
      box = Sandbox.new(@api, data, expected)
      wait ? box.wait(timeout: timeout) : box
    end
  end

  # A command snapshot including binary output and the exit code when finished.
  class SandboxJob
    attr_reader :sandbox, :job, :pending, :output, :exit_code

    def initialize(api, sandbox, data)
      @api = api
      @sandbox = sandbox
      @job = data.fetch("job")
      @pending = data.fetch("pending", false)
      @output = Base64.strict_decode64(data["output"].to_s)
      @exit_code = data["exit_code"]
    end

    # Combined output as UTF-8.
    def text = output.dup.force_encoding("UTF-8").scrub

    # Wait for completion. A nonzero exit code is a normal result.
    def wait(timeout: 60)
      result = @api.poll(self, timeout) do |remaining|
        SandboxJob.new(@api, sandbox, @api.get(@api.job_path(sandbox.id, job), operation: job, timeout: remaining))
      end
      raise Error.new("Missing exit code", kind: "sandbox_failed", operation_id: job) if result.exit_code.nil?

      result
    end
  end
end
