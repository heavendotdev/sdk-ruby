# frozen_string_literal: true

module Heaven
  # A request that Heaven refused, or one that got no usable answer.
  #
  # Branch on #code. Show #message, whose wording can change. Heaven can add
  # codes, so keep a default branch. Three codes come from the SDK itself.
  # +no_answer+ means that no usable answer arrived. +sandbox_failed+ and
  # +job_failed+ mean that a wait ended without the result it was for.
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
    # The command to look at.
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

    attr_writer :run, :job # :nodoc:

    def initialize(message, code:, status: nil, field: nil, permission: nil, state: nil, run: nil, job: nil,
                   limit: nil, missing_micros: nil, retry_after_seconds: nil, idempotency_key: nil)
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
    end

    def inspect = "#<#{self.class.name} code=#{code.inspect} status=#{status.inspect} message=#{message.inspect}>"
  end
end
