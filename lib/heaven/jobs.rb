# frozen_string_literal: true

module Heaven
  # A command in the list of a sandbox's commands.
  # [id] its job ID, for SandboxJobs#get.
  # [submitted_at] when Heaven received it, an RFC 3339 time.
  # [expired] true when it is so old that Heaven no longer keeps its output.
  SandboxJobSummary = Data.define(:id, :submitted_at, :expired)

  # Finds the commands of a sandbox again. Use Sandbox#jobs. Nothing here runs a
  # command.
  class SandboxJobs
    def initialize(api, sandbox) # :nodoc:
      @api = api
      @sandbox = sandbox
    end

    # The commands of the sandbox, newest first, as SandboxJobSummary. It also
    # works while the sandbox is stopped or paused, and a project key needs the
    # +logs+ permission. Without a block it returns an Enumerator:
    #
    #   box.jobs.list.first(3).map(&:id)
    #
    # It reads a page of up to 200 only when the last one is used up.
    def list
      return enum_for(:list) unless block_given?

      request = ->(cursor) { Contract.jobs_request(@sandbox.id, limit: Contract::MAX_PAGE, cursor: cursor) }
      @api.pages(request) do |page|
        Wire.answer(Contract::JobPage, page, :jobs).jobs.each do |raw|
          job = Contract::JobSummary.from(raw)
          yield SandboxJobSummary.new(id: job.job, submitted_at: job.submitted_at, expired: job.expired)
        end
      end
      nil
    end

    # Go on with a command by its job ID, as a SandboxJob to stream, wait for
    # or cancel. This never runs it again. With +after+, the +next+ of the last
    # output that you have used, SandboxJob#stream begins with what came after
    # it. SandboxJob#wait has all the output either way. A project key needs
    # the +result+ permission.
    def get(job_id, after: nil)
      after = Wire.cursor(after)
      SandboxJob.new(@api, @sandbox, @api.read_job(@sandbox.id, job_id), after: after)
    end

    def inspect = "#<#{self.class.name} sandbox=#{@sandbox.id.inspect}>"
  end
end
