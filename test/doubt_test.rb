# frozen_string_literal: true

require_relative "test_helper"

# Error#outcome_unknown? says whether a change may have been made, whatever
# its last answer was. That answer keeps its code and status.
class DoubtTest < HeavenTest
  CHANGES = {
    "create" => ->(api, _, **o) { api.create("web", wait: false, **o) },
    "get_or_create" => ->(api, _, **o) { api.get_or_create("new", wait: false, **o) },
    "exec" => ->(_, box, **o) { box.exec("make", wait: false, **o) },
    "stop" => ->(_, box, **o) { box.stop(**o) },
    "delete" => ->(_, box, **o) { box.delete(**o) },
    "snapshot" => ->(_, box, **o) { box.snapshot("save", **o) },
    "write_file" => ->(_, box, **o) { box.write_file("/work/a", "x", **o) },
    "edit" => ->(_, box, **o) { box.fs.edit("/work/a", "x", "y", **o) },
    "fs.write" => ->(_, box, **o) { box.fs.write("/work/a", "x", **o) }
  }.freeze
  READS = {
    "get" => ->(api, _) { api.get("s") },
    "result" => ->(_, box) { box.result("j") },
    "fs.list" => ->(_, box) { box.fs.list("/work") },
    "fs.search" => ->(_, box) { box.fs.search("/work", "a") },
    "fs.stat" => ->(_, box) { box.fs.stat("/work") },
    "fs.exist?" => ->(_, box) { box.fs.exist?("/work") },
    "fs.read" => ->(_, box) { box.fs.read("/work/a") },
    "jobs.list" => ->(_, box) { box.jobs.list.to_a },
    "jobs.get" => ->(_, box) { box.jobs.get("j") }
  }.freeze
  AGAIN = "Send it again with idempotency key k to find out. It is never made twice."

  # A client whose requests after the first read of sandbox s get +answers+
  # in turn, and the last one from then on.
  def answering(*answers)
    ready = false
    client, fake = serve do |r|
      next refusal(404, "not_found") if r.line == "GET /v2/sandboxes/new"
      next sandbox("running") unless ready

      answers.size > 1 ? answers.shift : answers.first
    end
    box = client.sandboxes.get("s")
    fake.seen.clear
    ready = true
    [client.sandboxes, box, fake]
  end

  # The error of a call, and the requests that were sent for it.
  def failure(call, *answers, **options)
    api, box, fake = answering(*answers)
    error = assert_raises(Heaven::Error) { call.call(api, box, **options) }
    [error, fake.seen.reject { _1.line == "GET /v2/sandboxes/new" }]
  end

  def assert_doubt(name, error, status, code)
    assert_equal [status, code, "k", true], [error.status, error.code, error.idempotency_key, error.outcome_unknown?], name
    # The key is the ID that the command has if it started.
    assert_equal [name == "exec" ? "k" : nil], [error.job], name
  end

  def test_a_503_can_come_after_heaven_accepted_the_change
    CHANGES.each do |name, call|
      error, seen = failure(call, refusal(503, "unavailable", retry_after_seconds: 1), idempotency_key: "k")
      assert_doubt(name, error, 503, "unavailable")
      assert_equal "Refused with unavailable.", error.message # Heaven's own says what to do.
      assert_equal [4, 1, ["k"]], [seen.size, seen.map(&:body).uniq.size, seen.map(&:key).uniq], name

      error, seen = failure(call, refusal(503, "unavailable"), idempotency_key: "k")
      assert_doubt(name, error, 503, "unavailable")
      assert_equal 1, seen.size, name
    end
  end

  def test_a_refusal_does_not_settle_what_an_earlier_try_did
    [:drop, [502, "<html>Bad gateway</html>"], [200, "cut sho"], refusal(503, "unavailable", retry_after_seconds: 1)].each do |first|
      # How often each refusal comes. A kept connection that closes is
      # replaced at once, and is not one of the four tries.
      { refusal(403, "permission_missing", permission: "exec") => 1, refusal(409, "wrong_state", state: "paused") => 1,
        refusal(429, "too_many_requests", retry_after_seconds: 1) => (first == :drop ? 4 : 3) }.each do |last, tries|
        CHANGES.each do |name, call|
          error, seen = failure(call, first, last, idempotency_key: "k")
          code = last[1][:error][:code]
          assert_doubt(name, error, last[0], code)
          assert_equal "Refused with #{code}. An earlier try may have made the change all the same. #{AGAIN}", error.message
          assert_equal last[1][:error].slice(:permission, :state, :retry_after_seconds).values,
                       [error.permission, error.state, error.retry_after_seconds].compact
          assert_equal [1 + tries, ["k"]], [seen.size, seen.map(&:key).uniq], "#{name} after #{first} and #{code}"
        end
      end
    end
  end

  # Heaven can know that it sent the change on before, in an earlier request.
  def test_a_refusal_can_say_itself_that_an_earlier_request_may_have_made_the_change
    CHANGES.each do |name, call|
      error, seen = failure(call, refusal(409, "wrong_state", state: "paused", outcome_unknown: true), idempotency_key: "k")
      assert_doubt(name, error, 409, "wrong_state")
      assert_equal ["Refused with wrong_state.", "paused", 1], [error.message, error.state, seen.size], name

      # Once it was said, a later refusal does not take it back.
      busy = refusal(429, "too_many_requests", retry_after_seconds: 1, outcome_unknown: true)
      error, seen = failure(call, busy, refusal(403, "forbidden"), idempotency_key: "k")
      assert_doubt(name, error, 403, "forbidden")
      assert_equal 2, seen.size, name

      # Only true says so.
      [false, nil, "true", 1, {}].each do |other|
        error, = failure(call, refusal(409, "wrong_state", outcome_unknown: other), idempotency_key: "k")
        assert_equal [409, "wrong_state", "k", false, nil], [error.status, error.code, error.idempotency_key, error.outcome_unknown?, error.job],
                     "#{name} with #{other.inspect}"
      end
    end

    # A copy has no key of the caller. Uploading it again does no harm.
    [true, false].each do |sent_before|
      _, box, fake = answering(refusal(409, "wrong_state", outcome_unknown: sent_before))
      assert_fails(code: "wrong_state", status: 409, outcome_unknown?: sent_before) { box.upload(__FILE__, "/work/a") }
      assert_equal ["POST /v2/sandboxes/s/transfer"], fake.lines
    end

    # The same exec again finds the command, with the key that the SDK chose.
    error, seen = failure(CHANGES["exec"], refusal(409, "wrong_state", outcome_unknown: true))
    assert_equal [seen[0].key] * 2, [error.idempotency_key, error.job]
  end

  def test_a_command_in_doubt_can_be_found_by_the_key_that_the_sdk_chose
    error, seen = failure(CHANGES["exec"], refusal(503, "unavailable"))
    assert_equal [seen[0].key] * 2, [error.idempotency_key, error.job]
    client, = serve(job("running", job: error.job))
    assert_equal error.job, client.sandboxes.reconnect(sandbox: "s", job: error.job).id
  end

  def test_a_plain_refusal_leaves_nothing_in_doubt
    { 400 => "invalid_request", 403 => "forbidden", 409 => "wrong_state", 429 => "too_many_starts" }.each do |status, code|
      CHANGES.each do |name, call|
        error, seen = failure(call, refusal(status, code), idempotency_key: "k")
        assert_equal [status, code, "k", false, nil], [error.status, error.code, error.idempotency_key, error.outcome_unknown?, error.job], name
        assert_equal ["Refused with #{code}.", 1], [error.message, seen.size], name
      end
    end
    # Being busy is one too, however often Heaven says so.
    error, seen = failure(CHANGES["exec"], refusal(429, "too_many_requests", retry_after_seconds: 1))
    assert_equal [429, false, nil, 4], [error.status, error.outcome_unknown?, error.job, seen.size]
  end

  def test_a_read_changes_nothing_and_has_no_key
    READS.each do |name, call|
      [[refusal(503, "unavailable", retry_after_seconds: 1)], [:drop], [:drop, refusal(403, "forbidden")], [[502, "<html></html>"], refusal(429, "too_many_starts")],
       [refusal(409, "wrong_state", outcome_unknown: true)]].each do |answers|
        error, seen = failure(call, *answers)
        assert_equal [false, nil], [error.outcome_unknown?, error.idempotency_key], name
        refute_match(/idempotency key|earlier try/, error.message, name)
        assert_empty seen.map(&:key).compact, name
      end
    end
  end

  def test_what_never_left_this_computer_changed_nothing
    client, fake = serve(max_retries: 1)
    fake.close
    error = assert_fails(code: "no_answer", idempotency_key: "k", outcome_unknown?: false) { client.sandboxes.create("web", idempotency_key: "k") }
    assert_equal "The connection to Heaven failed. Try again in a moment.", error.message

    # But the first try left, and Heaven went away after it.
    client, fake = serve(max_retries: 1) do
      fake.instance_variable_get(:@server).close
      :drop
    end
    error = assert_fails(code: "no_answer", idempotency_key: "k", outcome_unknown?: true) { client.sandboxes.create("web", idempotency_key: "k") }
    assert_equal "The connection to Heaven failed. Try again in a moment. An earlier try may have made the change all the same. #{AGAIN}", error.message
    assert_equal 1, fake.seen.size
  end

  def test_a_snapshot_stays_in_doubt_while_it_waits_for_its_upload
    uploading = refusal(409, "snapshot_uploading", retry_after_seconds: 1)
    error, seen = failure(CHANGES["snapshot"], :drop, *[uploading] * 6, refusal(403, "forbidden"), idempotency_key: "k")
    assert_doubt("snapshot", error, 403, "forbidden")
    assert_equal [8, ["k"]], [seen.size, seen.map(&:key).uniq]
    error, = failure(CHANGES["snapshot"], *[uploading] * 6, refusal(403, "forbidden"), idempotency_key: "k")
    refute error.outcome_unknown?

    # Also when the caller's own time is over first.
    error, = failure(->(_, box, **o) { box.snapshot("save", timeout: 3, **o) }, :drop, uploading, idempotency_key: "k")
    assert_equal [Heaven::SandboxTimeout, "timeout", "k", true], [error.class, error.code, error.idempotency_key, error.outcome_unknown?]
  end

  def test_input_in_doubt_has_no_key_and_goes_on_with_the_same_bytes
    client, = serve(sandbox("running"), job("running"), :drop, refusal(409, "wrong_state", state: "paused"))
    input = client.sandboxes.get("s").exec("cat", stdin_open: true, wait: false)
    error = assert_fails(code: "wrong_state", state: "paused", job: "j", idempotency_key: nil, outcome_unknown?: true) { input.write_stdin("a") }
    assert_equal "Refused with wrong_state. An earlier try may have arrived all the same. Make the same call again to go on. No byte arrives twice.",
                 error.message
  end

  def test_a_wait_that_fails_after_the_change_was_accepted_is_not_a_doubt
    client, = serve(sandbox("running"), job("running"), refusal(403, "permission_missing", permission: "result"))
    assert_fails(code: "permission_missing", job: "j", outcome_unknown?: false) { client.sandboxes.get("s").exec("make") }
    client, = serve(sandbox("running"), job("running"), refusal(409, "wrong_state"))
    assert_fails(code: "wrong_state", outcome_unknown?: false) { client.sandboxes.get("s").exec("make", wait: false).cancel }
  end
end
