# frozen_string_literal: true

require_relative "test_helper"

# box.jobs, which finds commands again, and the time limit of a command.
class JobsTest < HeavenTest
  def summary(job, expired: false) = { job: job, submitted_at: "2026-12-22T10:00:00Z", expired: expired }
  def page(*jobs, **more) = [200, { sandbox: "s", jobs: jobs, **more }]

  # The sandbox s, and what came after it was read.
  def box(*script, **options, &answer)
    client, fake = answer ? serve(**options) { |r| r.path == "/v2/sandboxes/s" ? sandbox("running") : answer.call(r) } : serve(sandbox("running"), *script, **options)
    found = client.sandboxes.get("s")
    fake.seen.clear
    [found, fake]
  end

  def test_list_reads_every_page_also_after_a_short_or_empty_one
    # The last page has a null cursor, or none.
    [{ next_cursor: nil }, {}].each do |last|
      box, fake = box(page(summary("a"), next_cursor: "c1"), page(next_cursor: "c2"), page(summary("b", expired: true), **last))
      assert_equal [["a", "2026-12-22T10:00:00Z", false], ["b", "2026-12-22T10:00:00Z", true]], box.jobs.list.map { _1.to_h.values }
      assert_equal ["GET /v2/sandboxes/s/jobs?limit=200", "GET /v2/sandboxes/s/jobs?limit=200&cursor=c1",
                    "GET /v2/sandboxes/s/jobs?limit=200&cursor=c2"], fake.lines
      assert_empty fake.seen.map(&:key).compact # Nothing is changed.
    end
  end

  def test_list_reads_a_page_only_when_it_is_needed
    box, fake = box { |r| page(summary("a#{r.query['cursor']}"), summary("b#{r.query['cursor']}"), next_cursor: "#{r.query['cursor']}1") }
    jobs = box.jobs.list
    assert_instance_of Enumerator, jobs
    assert_empty fake.seen
    assert_equal %w[a b], jobs.first(2).map(&:id)
    assert_equal 1, fake.seen.size
    assert_equal %w[a b a1], jobs.first(3).map(&:id)
    assert_equal 3, fake.seen.size

    seen = []
    box, = box(page(summary("a"), next_cursor: nil))
    assert_nil(box.jobs.list { seen << _1.id })
    assert_equal ["a"], seen
    # An end that the block runs into itself is not the end of the list.
    box, = box(page(summary("a"), next_cursor: nil))
    assert_raises(StopIteration) { box.jobs.list { raise StopIteration } }
  end

  def test_no_list_reads_the_same_pages_for_ever
    lists = { "jobs" => [->(box, _) { box.jobs.list.to_a }, { jobs: [] }],
              "sandboxes" => [->(_, api) { api.list }, { sandboxes: [] }],
              "files" => [->(box, _) { box.fs.list("/work") }, { sandbox: "s", entries: [] }] }
    lists.each do |name, (call, empty)|
      # The same cursor again, two that take turns, and none at all.
      { %w[a a] => 2, %w[a b a] => 3, [""] => 1, [5] => 1 }.each do |cursors, requests|
        client, fake = serve(sandbox("running"), *cursors.map { [200, { **empty, next_cursor: _1 }] })
        box = client.sandboxes.get("s")
        error = assert_fails(code: "no_answer", outcome_unknown?: false) { call.call(box, client.sandboxes) }
        assert_match(/does not say where the list goes on/, error.message)
        assert_equal requests, fake.seen.size - 1, "#{name} with #{cursors}"
      end
    end
  end

  def test_a_refused_or_unreadable_list_is_an_error
    box, = box(refusal(403, "permission_missing", permission: "logs"))
    assert_fails(code: "permission_missing", permission: "logs") { box.jobs.list.to_a }
    [{}, { jobs: nil }, *summary("a").keys.map { { jobs: [summary("a").except(_1)] } }].each do |answer|
      box, = box([200, { sandbox: "s", next_cursor: nil, **answer }])
      assert_raises(KeyError, answer.inspect) { box.jobs.list.to_a }
    end
  end

  def test_wait_and_cancel_keep_the_saved_place_for_a_stream
    [:wait, :cancel].each do |action|
      box, fake = box(job("running"), job("finished", stdout: "onetwo", next: "6", exit_code: 0),
                      job("finished", stdout: "two", next: "6"), job("finished", next: "6"))
      found = box.jobs.get("j", after: "3")
      done = action == :wait ? found.wait : found.cancel(wait: false)
      assert_equal ["two"], done.stream.map(&:stdout)
      assert_includes fake.lines, "GET /v2/sandboxes/s/jobs/j/logs?after=3&wait_seconds=20"
    end
  end

  def test_get_goes_on_with_a_command_after_what_was_used_and_never_runs_it_again
    box, fake = box(job("running", stdout: "one", next: "3"), job("finished", stdout: "two", next: "6"), job("finished", next: "6"),
                    job("finished", stdout: "onetwo", exit_code: 4))
    job = box.jobs.get("j", after: "3")
    assert_equal ["j", "running", box], [job.id, job.state, job.sandbox]
    assert_equal ["two"], job.stream.map(&:stdout)
    done = job.wait
    assert_equal ["onetwo", 4], [done.stdout, done.exit_code]
    assert_equal ["GET /v2/sandboxes/s/jobs/j", "GET /v2/sandboxes/s/jobs/j/logs?after=3&wait_seconds=20",
                  "GET /v2/sandboxes/s/jobs/j/logs?after=6&wait_seconds=20", "GET /v2/sandboxes/s/jobs/j?wait_seconds=20"], fake.lines

    # Another place, or the start, can still be chosen.
    { {} => nil, { after: "" } => nil, { after: "3" } => "3" }.each do |given, from|
      box, fake = box(job("running"), job("finished", next: "9"))
      box.jobs.get("j", **given).stream.to_a
      assert_equal [from], [fake.seen.last.query["after"]]
    end
    box, fake = box(job("running"), job("finished", next: "9"))
    box.jobs.get("j", after: "3").stream(after: "5").to_a
    assert_equal "5", fake.seen.last.query["after"]
  end

  def test_get_refuses_what_is_no_id_or_cursor_before_it_sends_anything
    box, fake = box()
    [["../j"], [""], [nil], ["j", { after: 3 }], ["j", { after: false }]].each do |job, options|
      assert_raises(ArgumentError) { box.jobs.get(job, **options.to_h) }
    end
    assert_empty fake.seen
    box, = box(refusal(404, "not_found"))
    assert_fails(code: "not_found", job: "j") { box.jobs.get("j") }
  end

  LIMIT = { code: "execution_timeout", message: "The command reached its time limit." }.freeze

  def test_a_command_that_reached_its_time_limit_says_so_with_its_real_exit_code
    # A program can end with 0 after SIGTERM, with 143, or with nothing.
    [0, 143, nil].each do |code|
      ended = job("cancelled", reason: LIMIT, exit_code: code, stdout: "ok 1\n", stdout_bytes: 5, next: "5")
      { "exec" => [->(box) { box.exec("make", execution_timeout_seconds: 5) }, ended],
        "exec_argv" => [->(box) { box.exec_argv(["make"], execution_timeout_seconds: 5) }, ended],
        "live" => [->(box) { box.exec("make", execution_timeout_seconds: 5, on_stdout: ->(_) {}) }, job("running"), ended,
                   job("cancelled", reason: LIMIT, exit_code: code, stdout_bytes: 5, next: "5")],
        "wait" => [->(box) { box.exec("make", execution_timeout_seconds: 5, wait: false).wait }, job("running"), ended],
        "jobs.get" => [->(box) { box.jobs.get("j").wait }, ended] }.each do |name, (call, *script)|
        box, fake = box(*script)
        # Only a command without an exit code is an error, as before.
        done = if code then call.call(box)
               else assert_fails(Heaven::SandboxFailed, code: "job_failed", state: "cancelled", job: "j") { call.call(box) }.handle
               end
        assert_equal ["cancelled", "execution_timeout", LIMIT[:message], code, "ok 1\n"],
                     [done.state, done.reason.code, done.reason.message, done.exit_code, done.stdout], name
        assert_operator fake.seen.count { _1.method == "POST" }, :<=, 1, name
      end
    end
  end

  def test_the_time_limit_of_a_command_is_not_the_wait_or_the_time_for_input
    box, fake = box { job("running") }
    assert_raises(Heaven::SandboxTimeout) { box.exec("make", timeout: 2, execution_timeout_seconds: 60) }
    box.exec("cat", stdin_open: true, stdin_timeout_seconds: 30, execution_timeout_seconds: 86_400, wait: false)
    box.exec("make", timeout: 2, wait: false)
    assert_equal [{ "command" => "make", "execution_timeout_seconds" => 60, "wait_seconds" => 1 },
                  { "command" => "cat", "stdin_open" => true, "stdin_timeout_seconds" => 30, "execution_timeout_seconds" => 86_400 },
                  { "command" => "make" }], fake.seen.select { _1.method == "POST" }.map(&:json)
  end
end
