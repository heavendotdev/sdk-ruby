# frozen_string_literal: true

module Heaven
  # The typed answers. Each keeps the whole decoded +data+ in +raw+, so a
  # field Heaven adds is there before the SDK names it. Field meanings are
  # in docs/openapi.json, under the schema each class names.

  # One answer: its decoded +data+, HTTP status and headers.
  # +heaven_request_id+ is Heaven-Request-Id (quote it to support);
  # +exit_status+ is Heaven-Exit-Status, the status the command ends with
  # over SSH: 1 when some targets of a change failed.
  Response = Data.define(:data, :status, :headers, :heaven_request_id, :exit_status)

  # A Computer as a list shows it (ComputerListEntry).
  Computer = Data.define(:id, :name, :pool, :pool_id, :state, :state_message, :access,
                         :ssh_dest, :url, :tags, :created_at, :raw) do
    def self.from_json(d)
      new(id: d["id"], name: d["name"], pool: d["pool"], pool_id: d["pool_id"], state: d["state"],
          state_message: d["state_message"], access: d["access"], ssh_dest: d["ssh_dest"], url: d["url"],
          tags: d["tags"] || [], created_at: d["created_at"], raw: d)
    end
  end

  # One page of Computers (ComputerList). +total+ counts every match;
  # +next+ is the next page's +after+, nil on the last page.
  ComputerPage = Data.define(:computers, :total, :next, :raw) do
    def self.from_json(d)
      new(computers: (d["computers"] || []).map { Computer.from_json(_1) }, total: d["total"],
          next: d["next"], raw: d)
    end
  end

  # One Computer with its latest operations (InspectResult). +withheld+
  # names the parts the credential may not read.
  ComputerDetails = Data.define(:id, :name, :pool, :state, :state_message, :ssh_dest, :url,
                                :operations, :withheld, :raw) do
    def self.from_json(d)
      view = d["computer"] || {}
      saved = view["computer"] || {}
      new(id: saved["id"], name: saved["name"], pool: view["pool_name"], state: view["state"],
          state_message: view["state_message"], ssh_dest: view["ssh_dest"], url: view["url"],
          operations: (d["operations"] || []).map { Operation.from_json(_1) },
          withheld: d["withheld"] || [], raw: d)
    end
  end

  # An accepted change to one Computer (Operation). +state+ is
  # "accepted" (saved and unfinished), "complete", "failed" or
  # "superseded" (a newer change replaced it); +message+ explains a
  # failure.
  Operation = Data.define(:id, :kind, :computer_id, :state, :message, :error_code, :created_at,
                          :completed_at, :raw) do
    def self.from_json(d)
      new(id: d["id"], kind: d["kind"], computer_id: d["computer_id"], state: d["state"],
          message: d["message"], error_code: d["error_code"], created_at: d["created_at"],
          completed_at: d["completed_at"], raw: d)
    end

    # Whether it has reached its final state.
    def done? = state != "accepted"
    def complete? = state == "complete"
  end

  # A change across several Computers or account steps (OperationGroup),
  # with its member +operations+ as they are now.
  OperationGroup = Data.define(:id, :kind, :state, :message, :operations, :steps, :raw) do
    def self.from_json(d)
      new(id: d["id"], kind: d["kind"], state: d["state"], message: d["message"],
          operations: (d["operations"] || []).map { Operation.from_json(_1) }, steps: d["steps"] || [], raw: d)
    end

    def done? = state != "accepted"
    def complete? = state == "complete"
  end

  # The answer to a create (OperationResult): its +operation+, the
  # +request_id+ that sends it again safely, and where to reach it.
  Accepted = Data.define(:operation, :request_id, :name, :ssh_dest, :url, :raw) do
    def self.from_json(d)
      new(operation: Operation.from_json(d["operation"] || {}), request_id: d["request_id"], name: d["name"],
          ssh_dest: d["ssh_dest"], url: d["url"], raw: d)
    end
  end

  # One Computer's part of a delete (RemovalResult): its +operation+ when
  # accepted, otherwise its refusal as +error+ (a Heaven::Error).
  Removal = Data.define(:computer_id, :computer, :operation, :error, :raw) do
    def self.from_json(d)
      target = d["computer"] || {}
      new(computer_id: target["id"], computer: target["name"],
          operation: d["operation"] && Operation.from_json(d["operation"]),
          error: d["error"] && Error.from_body(d["error"]), raw: d)
    end

    def accepted? = !operation.nil? && error.nil?
  end

  # The answer to a delete (RemovalResults): one Removal per Computer.
  # A refusal of some is in their +error+, not raised.
  DeleteResult = Data.define(:results, :request_id, :recovery, :raw) do
    def self.from_json(d)
      new(results: (d["results"] || []).map { Removal.from_json(_1) }, request_id: d["request_id"],
          recovery: d["recovery"], raw: d)
    end

    def accepted = results.select(&:accepted?)
    def failed = results.reject(&:accepted?)
  end

  # A bounded command's combined output and exit status (GuestOutput).
  # +output+ is binary; a silent command's null output is "". A nonzero
  # +exit_code+ is the command's answer, not an error.
  ExecResult = Data.define(:output, :exit_code, :raw) do
    def self.from_json(d)
      out = d["output"]
      new(output: out.nil? ? "".b : out.unpack1("m0"), exit_code: d["exit_code"], raw: d)
    end

    def success? = exit_code == 0

    # The output as UTF-8 text, invalid bytes replaced.
    def text = output.dup.force_encoding(Encoding::UTF_8).scrub
  end

  # An operation view answer: an Operation, or an OperationGroup when the
  # change spans several Computers.
  def self.operation_from_view(data)
    op = data["operation"] || {}
    op.key?("operations") ? OperationGroup.from_json(op) : Operation.from_json(op)
  end
end
