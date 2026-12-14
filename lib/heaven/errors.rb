# frozen_string_literal: true

module Heaven
  # The command a refusal's message tells the caller to run: +command+ is
  # the catalog's name ("pool start"), +line+ the command as the message
  # quotes it ("pool start web").
  ErrorAction = Data.define(:command, :line)

  # A refusal from Heaven, or a change whose outcome is not known.
  #
  # Every refusal is <tt>{"version":1,"error":{kind, message, ...}}</tt>
  # with an HTTP status per kind (docs/COMMANDS.md, "JSON contract and
  # durable requests"). Each kind has its subclass; a kind this SDK does
  # not know yet is a plain Heaven::Error carrying that kind. Branch on the
  # class or on #kind, and show #message, whose wording can change.
  class Error < StandardError
    # The error's category: "not_found", "conflict", ...
    attr_reader :kind
    # The explanation for a person.
    attr_reader :message
    # The HTTP status, or nil when no answer arrived.
    attr_reader :status
    # The change's request ID, when it has one. Sending the same change
    # again with it answers the first attempt and never does it twice.
    attr_reader :request_id
    # The operation to read before repeating the work.
    attr_reader :operation_id
    # The page that fixes it (Stripe's or Billing, for payment_required).
    attr_reader :url
    # The command the message suggests, as an ErrorAction, or nil.
    attr_reader :action
    # Seconds to wait before sending it again (busy, rate_limited, and
    # over_capacity for a server with no room, which the SDK never sends
    # again itself), or nil.
    attr_reader :retry_after
    # The Heaven-Request-Id header, to quote to support. It is a request
    # ID to retry with only when the command takes one.
    attr_reader :heaven_request_id
    # The decoded "error" object as sent, fields this SDK doesn't name
    # included.
    attr_reader :body

    def self.kind = "unknown"

    def initialize(message, kind: nil, status: nil, request_id: nil, operation_id: nil, url: nil,
                   action: nil, retry_after: nil, heaven_request_id: nil, body: nil)
      @message = message
      @kind = kind || self.class.kind
      @status = status
      @request_id = request_id
      @operation_id = operation_id
      @url = url
      @action = action
      @retry_after = retry_after
      @heaven_request_id = heaven_request_id
      @body = body || {}
      super("#{@kind}: #{message}")
    end

    # Set by the client: the request ID it sent, the wait a header gave, or
    # that the answer was a proxy's and not Heaven's own.
    attr_writer :request_id, :retry_after, :operation_id # :nodoc:
    attr_accessor :not_heavens # :nodoc:

    # Uncaught, the error prints its kind before its message.
    def detailed_message(highlight: false, **)
      "#{kind}: #{message} (#{self.class.name})"
    end

    def inspect
      "#<#{self.class.name} kind=#{kind.inspect} status=#{status.inspect} message=#{message.inspect}>"
    end

    # The exception for one "error" object, as an answer or a per-target
    # result carries it.
    def self.from_body(error, status: nil, heaven_request_id: nil)
      kind = (error["kind"] || "unknown").to_s
      action = error["action"]
      retry_after = error["retry_after"]
      project_errors = { "unauthorized" => UnauthenticatedError, "forbidden" => DeniedError,
                         "insufficient_credit" => PaymentRequiredError }
      (KINDS[kind] || project_errors[kind] || Error).new(
        (error["message"] || kind).to_s,
        kind: kind,
        status: status,
        request_id: error["request_id"],
        operation_id: error["operation_id"],
        url: error["url"],
        action: action.is_a?(Hash) ? ErrorAction.new(command: action["command"].to_s, line: action["line"].to_s) : nil,
        retry_after: retry_after.is_a?(Numeric) ? retry_after.to_i : nil,
        heaven_request_id: heaven_request_id,
        body: error
      )
    end
  end

  # +invalid+ (400): a wrong field, value, size or syntax.
  class InvalidError < Error; def self.kind = "invalid"; end
  # +unauthenticated+ (401): no credential, or one expired or revoked.
  class UnauthenticatedError < Error; def self.kind = "unauthenticated"; end
  # +denied+ (403): the credential may not do this.
  class DeniedError < Error; def self.kind = "denied"; end
  # +payment_required+ (402): #url is the page that pays it.
  class PaymentRequiredError < Error; def self.kind = "payment_required"; end
  # +not_found+ (404): nothing by that name that you may reach.
  class NotFoundError < Error; def self.kind = "not_found"; end
  # +conflict+ (409): the state refuses it, the name is taken, or a request
  # ID was reused for a different request.
  class ConflictError < Error; def self.kind = "conflict"; end
  # +over_capacity+ (409): the pool, its storage or its host is full.
  class OverCapacityError < Error; def self.kind = "over_capacity"; end
  # +busy+ (429): not accepted, nothing changed; send it again shortly.
  class BusyError < Error; def self.kind = "busy"; end
  # +rate_limited+ (429): not accepted; send it again after #retry_after.
  class RateLimitedError < Error; def self.kind = "rate_limited"; end
  # +unavailable+ (503): refused before anything changed, for a reason
  # that passes. The SDK also raises it for a read whose answer was lost,
  # and when it could not connect at all.
  class UnavailableError < Error; def self.kind = "unavailable"; end
  # +unknown+ (503): the outcome is not established, which never means
  # failed. A change that takes a request ID is sent again with the same
  # #request_id; any other is checked before it is repeated. The SDK also
  # raises it, with a nil #status, when a change's answer never arrived.
  class UnknownOutcomeError < Error; def self.kind = "unknown"; end

  # A 3xx, which the SDK never follows: the credential and a change's body
  # go only to the origin the client was given.
  class RedirectError < Error; def self.kind = "redirect"; end

  # Raised by Computers#create_and_wait when the create finished as
  # +failed+ or +superseded+. #operation is the operation as it ended.
  class OperationFailedError < Error
    def self.kind = "operation_failed"
    attr_reader :operation

    def initialize(message, operation:, **kw)
      @operation = operation
      super(message, operation_id: operation.id, **kw)
    end
  end

  # Raised by Computers#create_and_wait when the operation was still
  # +accepted+ at the deadline. The work goes on: wait for #operation
  # again to pick it up.
  class WaitTimeoutError < Error
    def self.kind = "wait_timeout"
    attr_reader :operation

    def initialize(message, operation:, **kw)
      @operation = operation
      super(message, operation_id: operation.id, **kw)
    end
  end

  # Each API kind's class.
  KINDS = [
    InvalidError, UnauthenticatedError, DeniedError, PaymentRequiredError, NotFoundError,
    ConflictError, OverCapacityError, BusyError, RateLimitedError,
    UnavailableError, UnknownOutcomeError
  ].to_h { |c| [c.kind, c] }.freeze
end
