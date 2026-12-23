# frozen_string_literal: true

require "timeout"
require_relative "test_helper"

# A create or fork with a caller's own key can answer a sandbox that is in use
# since an earlier call. Only a first start that never ran may be deleted when
# the call fails, whatever ends it.
class ReplayTest < HeavenTest
  MAKES = {
    "create" => ["POST /v2/sandboxes", ->(api, _, **o) { api.create("web", **o) }],
    "fork" => ["POST /v2/sandboxes/s/fork", ->(_, box, **o) { box.fork("copy", **o) }]
  }.freeze
  # Heaven is still changing these, but they are no first start.
  CHANGING = %w[pausing stopping deleting].freeze
  # What the call does not wait for. The last one is from a newer Heaven.
  SETTLED = %w[paused stopped deleted failed hibernating].freeze

  def new(state, **more) = sandbox(state, sandbox: "new", run: "r1", **more)

  # A Heaven that makes sandbox "new" in +first+, and then answers the reads of
  # its run in turn, and with the last one from then on. An answer that is a
  # Queue tells it that the request is there, and never comes.
  def making(first, *reads)
    client, fake = serve do |r|
      next sandbox("deleted", sandbox: "new") if r.method == "DELETE"
      next sandbox("stopped") if r.line == "GET /v2/sandboxes/s"

      answer = if r.method == "POST" then first
               else reads.size > 1 ? reads.shift : reads.first
               end
      answer.is_a?(Queue) ? answer.push(true) && sleep : answer
    end
    box = client.sandboxes.get("s")
    fake.seen.clear
    [client.sandboxes, box, fake]
  end

  def deletes(fake) = fake.lines.grep(/\ADELETE/)

  # Stop a call as Timeout.timeout does, once +arrived+ has something. Returns
  # its thread when that knows.
  def stop(arrived, &call)
    thread = Thread.new(&call)
    thread.report_on_exception = false
    arrived.pop
    thread.raise(Timeout::Error, "stopped")
    sleep 0.001 while thread.alive? && thread.pending_interrupt?
    thread
  end

  # Every way in which the wait for a new sandbox can fail, for the answers
  # that it got before. Gives the block the error and the requests.
  def each_failure(call, first, *reads, **options)
    api, box, fake = making(first, *reads, reads.last || first)
    yield "timeout", assert_raises(Heaven::SandboxTimeout) { call.call(api, box, timeout: 3, **options) }, fake

    api, box, fake = making(first, *reads, refusal(403, "permission_missing", permission: "status"))
    yield "a refused read", assert_fails(code: "permission_missing", run: "r1") { call.call(api, box, **options) }, fake

    arrived = Queue.new
    api, box, fake = making(first, *reads, arrived)
    thread = stop(arrived) { call.call(api, box, **options) }
    yield "a stopped thread", assert_raises(Timeout::Error) { thread.join }, fake
  end

  # The same for a call that is stopped before the answer to its change.
  def stopped_early(line, call, state, run: "r1", **options)
    arrived = Queue.new
    release = Queue.new
    client, fake = serve do |r|
      next sandbox("stopped") if r.line == "GET /v2/sandboxes/s"
      next sandbox("deleted", sandbox: "new") if r.method == "DELETE"

      arrived << true
      release.pop
      new(state, run: run)
    end
    box = client.sandboxes.get("s")
    fake.seen.clear
    thread = stop(arrived) { call.call(client.sandboxes, box, **options) }
    release << true
    assert_raises(Timeout::Error) { thread.join }
    assert_equal line, fake.lines.first
    deletes(fake)
  end

  def test_a_replay_that_is_no_first_start_is_kept_whatever_ends_the_wait
    MAKES.each do |name, (_, call)|
      CHANGING.each do |state|
        each_failure(call, new(state), idempotency_key: "k") do |how, error, fake|
          what = "#{name} of a #{state} sandbox, #{how}"
          assert_empty deletes(fake), what
          refute_match(/was deleted/, error.message, what)
          assert_equal ["new", state], [error.handle.id, error.handle.state], what if error.is_a?(Heaven::Error)
        end
      end
      SETTLED.each do |state|
        api, box, fake = making(new(state))
        error = assert_fails(Heaven::SandboxFailed, state: state) { call.call(api, box, idempotency_key: "k") }
        assert_equal ["new", 1], [error.handle.id, fake.seen.size], "#{name} of a #{state} sandbox"
      end
    end
  end

  def test_a_replay_that_is_no_first_start_is_kept_when_the_call_is_stopped_before_its_answer
    MAKES.each do |name, (line, call)|
      ["running", *CHANGING, *SETTLED].each do |state|
        assert_empty stopped_early(line, call, state, idempotency_key: "k"), "#{name} of a #{state} sandbox"
      end
    end
  end

  def test_a_first_start_that_was_seen_in_use_is_kept
    MAKES.each do |name, (_, call)|
      # Somebody pauses, stops or starts it anew meanwhile. A later answer that
      # looks like a first start changes nothing about that.
      seen = CHANGING.flat_map { |state| [[new(state)], [new(state), new("starting")]] }
      seen << [sandbox("starting", sandbox: "new", run: "r2")]
      seen << [sandbox("starting", sandbox: "other", run: "r1")] << [sandbox("queued", sandbox: "other", run: "r1"), new("queued")]
      seen.each do |reads|
        each_failure(call, new("queued"), *reads, idempotency_key: "k") do |how, _, fake|
          assert_empty deletes(fake), "#{name}, #{how} after #{reads.map { _1[1].slice(:sandbox, :state, :run) }}"
        end
      end
      SETTLED.each do |state|
        api, box, fake = making(new("queued"), new("starting"), new(state))
        assert_fails(Heaven::SandboxFailed, state: state) { call.call(api, box, idempotency_key: "k") }
        assert_empty deletes(fake), "#{name}, then #{state}"
      end

      # Nor does an answer that does not say what the sandbox does.
      api, box, fake = making(new("queued"), [200, { sandbox: "new", run: "r1" }])
      assert_raises(KeyError) { call.call(api, box, idempotency_key: "k") }
      assert_empty deletes(fake), name
    end
  end

  def test_a_first_start_that_never_ran_is_deleted_once_also_with_a_key
    MAKES.each do |name, (line, call)|
      [{ idempotency_key: "k" }, {}].each do |options|
        [[new("queued")], [new("starting")], [new("queued"), new("queued"), new("starting")]].each do |answers|
          each_failure(call, *answers, **options) do |how, error, fake|
            assert_equal ["DELETE /v2/sandboxes/new"], deletes(fake), "#{name} #{options}, #{how}"
            assert_match(/so it was deleted/, error.message) if how == "timeout"
          end
        end
        %w[queued starting].each do |state|
          assert_equal ["DELETE /v2/sandboxes/new"], stopped_early(line, call, state, **options), "#{name} #{options}"
          # An answer without the run does not say what was made.
          assert_empty stopped_early(line, call, state, run: nil, **options), "#{name} #{options}"
        end
      end
    end
  end

  # Nobody else has a key that the SDK made, so nobody would find the sandbox.
  def test_a_sandbox_of_the_sdks_own_key_is_still_deleted_when_the_call_fails
    MAKES.each do |name, (line, call)|
      api, box, fake = making(new("queued"), new("stopping"))
      assert_raises(Heaven::SandboxTimeout) { call.call(api, box, timeout: 3) }
      assert_equal ["DELETE /v2/sandboxes/new"], deletes(fake), name
      assert_equal ["DELETE /v2/sandboxes/new"], stopped_early(line, call, "running"), name
    end
  end

  def test_get_or_create_never_deletes_whatever_its_key_answers
    [{ idempotency_key: "k" }, {}].each do |options|
      ["queued", "starting", *CHANGING].each do |state|
        arrived = Queue.new
        [new(state), refusal(403, "forbidden"), arrived].each do |read|
          client, fake = serve do |r|
            next refusal(404, "not_found") if r.line == "GET /v2/sandboxes/web"
            next new(state) if r.method == "POST"

            read.is_a?(Queue) ? read.push(true) && sleep : read
          end
          if read.is_a?(Queue)
            assert_raises(Timeout::Error) { stop(arrived) { client.sandboxes.get_or_create("web", **options) }.join }
          else
            error = assert_raises(Heaven::Error) { client.sandboxes.get_or_create("web", timeout: 3, **options) }
            assert_equal "new", error.handle.id
          end
          assert_empty deletes(fake), "#{state} #{options}"
        end
      end
    end
  end
end
