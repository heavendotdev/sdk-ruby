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

  # The project selected by the API key, accessed through Client#sandboxes.
  class Sandboxes
    def initialize(client)
      @client = client
    end

    # Create and wait for running. Set +wait+ to false to return after acceptance.
    def create(name = nil, size: nil, seconds: nil, wait: true, timeout: 60, request_id: nil)
      data = post("create", request_id, name: name, size: size, seconds: seconds)
      box = Sandbox.new(self, data, "running")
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
      Sandbox.new(self, get("", sandbox: sandbox))
    end

    # Reconnect to a lifecycle operation by ticket.
    def ticket(ticket)
      Sandbox.new(self, get("", ticket: ticket))
    end

    # Read the project's sandbox snapshots.
    def list
      Array(get("")["sandboxes"]).map { |data| Sandbox.new(self, data) }
    end

    # Read the project, role and actions selected by this key.
    def project = @client.request("GET", "/v1/project/").data

    # Read project balances in microdollars.
    def wallet = get("wallet")

    def get(route, timeout: nil, **query) # :nodoc:
      @client.request("GET", "/v1/sandbox/#{route}", query: query, timeout: timeout).data
    rescue Error => e
      e.operation_id ||= query[:ticket] || query[:job]
      raise
    end

    def post(route, request_id, **fields) # :nodoc:
      @client.request("POST", "/v1/sandbox/#{route}", body: fields.compact,
                      request_id: request_id || Heaven.new_request_id).data
    end

    def upload(id, path, bytes, request_id) # :nodoc:
      @client.request("POST", "/v1/sandbox/file", query: { sandbox: id, path: path },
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
  class Sandbox
    attr_reader :id, :status, :ticket, :phase, :pending, :created_at

    def initialize(api, status, expected = nil)
      @api = api
      @status = status
      @expected = expected
      @id = status.fetch("sandbox")
      @created_at = status["created_at"]
      @ticket = status["ticket"]
      @phase = status.fetch("phase")
      @pending = status.fetch("pending", false)
    end

    # Poll the ticket for up to +timeout+ seconds without cancelling on timeout.
    def wait(timeout: 60)
      box = @api.poll(self, timeout) do |remaining|
        Sandbox.new(@api, @api.get("", ticket: ticket, timeout: remaining), @expected)
      end
      return box unless @expected
      return box if @expected == "running" && box.phase == "running"
      return box if @expected != "running" && box.phase == "closed" && box.status["outcome"] == @expected

      reason = box.status["reason"] || box.status["outcome"] || box.phase
      raise Error.new("Expected #{@expected}, got #{reason}", kind: "sandbox_failed", operation_id: ticket)
    end

    # Request cancellation of this ticket.
    def cancel(request_id: nil)
      Sandbox.new(@api, @api.post("modify", request_id, action: "cancel", ticket: ticket))
    end

    # Suspend with a checkpoint.
    def suspend(wait: true, timeout: 60, request_id: nil)
      box = Sandbox.new(@api, @api.post("modify", request_id, action: "suspend", sandbox: id), "suspended")
      wait ? box.wait(timeout: timeout) : box
    end

    # Resume the sandbox with an optional new size and lifetime.
    def resume(size: nil, seconds: nil, wait: true, timeout: 60, request_id: nil)
      data = @api.post("modify", request_id, action: "resume", sandbox: id, size: size, seconds: seconds)
      box = Sandbox.new(@api, data, "running")
      wait ? box.wait(timeout: timeout) : box
    end

    # Permanently delete this sandbox.
    def destroy(wait: true, timeout: 60, request_id: nil)
      box = Sandbox.new(@api, @api.post("delete", request_id, sandbox: id), "destroyed")
      wait ? box.wait(timeout: timeout) : box
    end

    # Run a command. Set +wait+ to false to return the job after acceptance.
    def exec(command, wait: true, timeout: 60, request_id: nil)
      key = request_id || Heaven.new_request_id
      data = @api.post("exec", key, sandbox: id, command: command, job: key)
      job = SandboxJob.new(@api, self, data)
      wait ? job.wait(timeout: timeout) : job
    end

    # Read a command result without running it again.
    def result(job)
      SandboxJob.new(@api, self, @api.get("result", sandbox: id, job: job))
    end

    # Read a chunk of bytes. Continue at the returned next offset while pending.
    def logs(job, offset: 0)
      data = @api.get("logs", sandbox: id, job: job, offset: offset)
      data.merge("output" => Base64.strict_decode64(data["output"].to_s))
    end

    # Read the guest file as a binary string.
    def read_file(path) = @api.get("file", sandbox: id, path: path)

    # Upload a binary string and return the byte count.
    def write_file(path, bytes, request_id: nil) = @api.upload(id, path, bytes, request_id)

    # Inspect storage charges and expiry for a saved sandbox.
    def storage(save: nil)
      @api.get("storage", **{ sandbox: id, save: save }.compact)
    end

    # Quote an extension in seconds without applying it.
    def quote(seconds)
      @api.post("quote", nil, sandbox: id, seconds: seconds)
    end

    # Apply a reviewed storage quote by ID.
    def extend_storage(quote, request_id: nil)
      @api.post("extend", request_id, sandbox: id, quote: quote)
    end

    # Publish a private preview by default. Choose link with expires_in or public to share.
    def preview(port, visibility: "private", expires_in: nil, request_id: nil)
      @api.post("preview", request_id, sandbox: id, port: port, visibility: visibility, expires_in: expires_in)
    end

    # List active previews.
    def previews = Array(@api.get("preview", sandbox: id)["previews"])

    # Withdraw this preview if its revision matches.
    def withdraw(name, revision, request_id: nil)
      @api.post("withdraw", request_id, sandbox: id, name: name, revision: revision).fetch("withdrawn")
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
        data = @api.get("result", sandbox: sandbox.id, job: job, timeout: remaining)
        SandboxJob.new(@api, sandbox, data)
      end
      raise Error.new("Missing exit code", kind: "sandbox_failed", operation_id: job) if result.exit_code.nil?

      result
    end
  end
end
