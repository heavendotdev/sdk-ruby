# frozen_string_literal: true

module Heaven
  # A request that Heaven refused, or one that got no usable answer.
  #
  # Branch on #code. Show #message, whose wording can change. Heaven can add
  # codes, so keep a default branch. Some codes come from the SDK itself.
  # +no_answer+ means that no usable answer arrived. +sandbox_failed+ and
  # +job_failed+ mean that a wait ended without the result it was for.
  # +stdin_closed+, +stdin_offset+ and +stdin_conflict+ are about
  # SandboxJob#write_stdin.
  class Error < StandardError
    # Why it failed, such as "insufficient_credit".
    attr_reader :code
    # The HTTP status, or nil when no answer arrived.
    attr_reader :status
    # The option or field that is wrong.
    attr_reader :field
    # The permission that the key lacks.
    attr_reader :permission
    # The state that ruled the request out.
    attr_reader :state
    # The run to look at.
    attr_reader :run
    # The command to look at. After an exec whose outcome is not known, the ID
    # that the command has if it started.
    attr_reader :job
    # The limit that was hit.
    attr_reader :limit
    # How much credit is missing, in millionths of a US dollar.
    attr_reader :missing_micros
    # Nothing is wrong with the request. The SDK sent it again after this
    # wait, and it was still refused.
    attr_reader :retry_after_seconds
    # The key that the change was sent with. Send the same change with it
    # again and it is never done twice.
    attr_reader :idempotency_key

    # The sandbox or command that is there although the call failed, if the
    # SDK has it.
    attr_reader :handle

    attr_writer :run, :job, :handle, :idempotency_key, :outcome_unknown # :nodoc:

    def initialize(message, code:, status: nil, field: nil, permission: nil, state: nil, run: nil, job: nil,
                   limit: nil, missing_micros: nil, retry_after_seconds: nil, idempotency_key: nil,
                   outcome_unknown: false)
      super(message)
      @code = code
      @status = status
      @field = field
      @permission = permission
      @state = state
      @run = run
      @job = job
      @limit = limit
      @missing_micros = missing_micros
      @retry_after_seconds = retry_after_seconds
      @idempotency_key = idempotency_key
      @outcome_unknown = outcome_unknown
    end

    # True when the change may have been made although no answer says so. This
    # can be with any #code: Heaven can accept a change and still answer
    # +unavailable+, or refuse a request that was sent before, by this call or
    # an earlier one. It is false for reads and for requests that never left
    # this computer.
    #
    # Send the same change with the same options again to find out: with
    # +idempotency_key+ if there is one, or the same bytes for
    # SandboxJob#write_stdin. It is never made twice.
    #
    # Only when #code is +outcome_unknown+ does that not help. The sandbox itself
    # does not know then, and the same key only gets the same answer. Look at
    # the path, and never just send the change with a new key. Look at it too
    # after a copy or a SandboxFiles#write of more than 1 MiB, which have no key.
    def outcome_unknown? = @outcome_unknown

    # The same error of a change that an earlier try may have made.
    def after_doubt(key) # :nodoc:
      again = " Send it again with idempotency key #{key} to find out. It is never made twice." if key
      error = exception("#{message} An earlier try may have #{key ? "made the change" : "arrived"} all the same.#{again}")
      error.idempotency_key = key
      error.outcome_unknown = true
      error
    end

    def inspect = "#<#{self.class.name} code=#{code.inspect} status=#{status.inspect} message=#{message.inspect}>"
  end
end
