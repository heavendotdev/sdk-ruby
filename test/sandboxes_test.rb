# frozen_string_literal: true

require "timeout"
require_relative "test_helper"

class SandboxesTest < HeavenTest
  def test_create_sends_what_was_set_and_waits_for_its_own_run
    client, fake = serve(sandbox("queued", run: "r1"), sandbox("starting", run: "r1"), sandbox("running", run: "r1"))
    box = client.sandboxes.create("web", size: "small", stop_after_seconds: 60, idle_timeout_seconds: 0,
                                         labels: { team: "web" }, budget_micros: 5, outbound: "off", idempotency_key: "k")
    assert_equal %w[running 2026-12-21T17:20:04Z], [box.state, box.created_at]
    assert_equal({ "name" => "web", "size" => "small", "stop_after_seconds" => 60, "idle_timeout_seconds" => 0,
                   "labels" => { "team" => "web" }, "budget_micros" => 5, "outbound" => "off" }, fake.seen[0].json)
    assert_equal "k", fake.seen[0].key
    assert_equal ["POST /v2/sandboxes"] + (["GET /v2/runs/r1?wait_seconds=20"] * 2), fake.lines
    assert_equal [0, 0, 0.25], fake.seen.map { _1.at - 1000 }
  end

  def test_a_sandbox_that_does_not_start_is_deleted
    answers = lambda do |read, delete = sandbox("deleted")|
      ->(r) { { "GET" => read, "DELETE" => delete }.fetch(r.method, sandbox("queued")) }
    end
    client, fake = serve(&answers[sandbox("queued")])
    error = assert_raises(Heaven::SandboxTimeout) { client.sandboxes.with_sandbox(timeout: 3) { flunk "it never ran" } }
    assert_match(/so it was deleted/, error.message)
    assert_equal "DELETE /v2/sandboxes/s", fake.lines.last

    client, fake = serve(&answers[refusal(403, "permission_missing")])
    assert_fails(code: "permission_missing", run: "r") { client.sandboxes.create }
    assert_equal "DELETE /v2/sandboxes/s", fake.lines.last

    # The caller stops the thread, as Timeout.timeout does.
    arrived = Queue.new
    client, fake = serve do |r|
      arrived.push(true) && sleep if r.method == "GET"
      sandbox(r.method == "DELETE" ? "deleted" : "queued")
    end
    thread = Thread.new { client.sandboxes.create }
    arrived.pop
    thread.raise(Timeout::Error, "stopped")
    thread.report_on_exception = false
    assert_raises(Timeout::Error) { thread.join }
    assert_equal "DELETE /v2/sandboxes/s", fake.lines.last

    client, = serve(&answers[sandbox("queued"), refusal(403, "permission_missing")])
    error = assert_fails(code: "cleanup_failed", run: "r") { client.sandboxes.create(timeout: 1) }
    assert_match(/\ASandbox s did not start, and deleting it failed/, error.message)
  end

  def test_create_deletes_nothing_that_can_hold_work_or_is_already_gone
    # A repeated request answers what became of the first one.
    client, fake = serve(sandbox("stopped", reason: { code: "idle", message: "Nothing used it." }))
    error = assert_fails(Heaven::SandboxFailed, state: "stopped") { client.sandboxes.create(idempotency_key: "k") }
    assert_equal "Sandbox s is stopped, not running. Nothing used it.", error.message
    assert_equal 1, fake.seen.size

    client, fake = serve(sandbox("queued"), sandbox("failed"))
    assert_fails(Heaven::SandboxFailed, state: "failed") { client.sandboxes.create }
    assert_equal 2, fake.seen.size

    client, fake = serve(sandbox("queued"))
    assert_equal "queued", client.sandboxes.create(wait: false).state
    assert_equal 1, fake.seen.size
  end

  def test_with_sandbox_deletes_the_sandbox_when_the_block_raises
    client, fake = serve(sandbox("running"), sandbox("deleted"))
    assert_raises(ArgumentError) { client.sandboxes.with_sandbox { raise ArgumentError, "block" } }
    assert_equal ["POST /v2/sandboxes", "DELETE /v2/sandboxes/s?wait_seconds=20"], fake.lines
  end

  def test_each_change_ends_in_its_own_state_or_says_why_not
    { "start" => ["running", ->(box) { box.start(stop_after_seconds: 60, discard_memory: true) },
                   { "stop_after_seconds" => 60, "discard_memory" => true }],
      "stop" => ["stopped", ->(box) { box.stop }, {}],
      "pause" => ["paused", ->(box) { box.pause }, {}],
      "resume" => ["running", ->(box) { box.resume }, {}],
      "fork" => ["running", ->(box) { box.fork("copy") }, { "name" => "copy", "source_run" => "r" }] }.each do |action, (goal, change, body)|
      client, fake = serve(sandbox("stopped"), sandbox(goal),
                           sandbox("failed", reason: { code: "start_failed", message: "Heaven could not start it." }))
      box = client.sandboxes.get("s")
      assert_equal goal, change[box].state
      assert_equal ["POST /v2/sandboxes/s/#{action}", body], [fake.lines[1], fake.seen[1].json]
      error = assert_fails(Heaven::SandboxFailed, code: "sandbox_failed", state: "failed") { change[box] }
      assert_equal "Sandbox s is failed, not #{goal}. Heaven could not start it.", error.message
      assert_equal "start_failed", error.handle.reason.code
    end
    client, = serve(sandbox("failed"), sandbox("failed"))
    assert_equal "failed", client.sandboxes.get("s").delete.state
  end

  def test_a_wait_that_timed_out_goes_on_from_its_handle
    client, fake = serve(sandbox("running"), sandbox("stopping"), sandbox("stopped"))
    error = assert_raises(Heaven::SandboxTimeout) { client.sandboxes.get("s").stop(timeout: 0) }
    assert_equal "stopped", error.handle.wait.state
    assert_equal ["POST /v2/sandboxes/s/stop", "GET /v2/runs/r?wait_seconds=20"], fake.lines.drop(1)
  end

  def test_exec_waits_as_long_as_the_command_runs_without_running_it_twice
    fake = nil
    client, fake = serve do |r|
      next sandbox("running") if r.path == "/v2/sandboxes/s"
      next :drop if fake.seen.size == 2

      TestClock.time += 20 # held for as long as it was asked to
      fake.seen.size < 40 ? job("running") : job("finished", exit_code: 7, stdout: "out\n", stderr: "err\n")
    end
    result = client.sandboxes.get("s").exec("make", idempotency_key: "j")
    assert_operator TestClock.now, :>, 1700, "it gave up early"
    assert_equal ["j", 7, "out\n", "err\n"], [result.id, result.exit_code, result.stdout, result.stderr]
    # The first request waits only briefly for the end. Later reads go by
    # the job ID, so a lost answer cannot start the command again.
    assert_equal [["POST /v2/sandboxes/s/exec", { "command" => "make", "wait_seconds" => 1 }, "j"]] * 2,
                 (fake.seen[1..2].map { [_1.line, _1.json, _1.key] })
    assert_equal ["GET /v2/sandboxes/s/jobs/j?wait_seconds=20"], fake.lines.drop(3).uniq
  end

  def test_a_time_limit_ends_only_the_wait
    client, fake = serve { |r| r.path == "/v2/sandboxes/s" ? sandbox("running") : job("running") }
    box = client.sandboxes.get("s")
    error = assert_raises(Heaven::SandboxTimeout) { box.exec("sleep 9", timeout: 3.5) }
    assert_equal "running", error.handle.state
    assert_in_delta 1003.5, TestClock.now
    assert_equal 1, fake.seen[1].json["wait_seconds"]
    fake.seen.drop(1).each_cons(2) do |before, r|
      assert_operator r.at - before.at, :>=, 0.25, "polled too fast"
      hold = r.query["wait_seconds"].to_i
      assert hold.zero? || hold + 1 <= 1003.5 - r.at
      assert_equal "GET", r.method
    end
  end

  def test_a_command_without_a_result_says_so_and_keeps_its_id
    client, = serve(sandbox("running"), job("unknown", reason: { code: "result_lost", message: "Heaven lost the result of this command." }),
                    job("running"), refusal(403, "permission_missing"))
    box = client.sandboxes.get("s")
    error = assert_fails(Heaven::SandboxFailed, code: "job_failed", job: "j", state: "unknown") { box.exec("make") }
    assert_equal "Command j has no exit code. Heaven lost the result of this command.", error.message
    assert_fails(code: "permission_missing", job: "j") { box.exec("make") }
  end

  def test_output_that_is_not_text_keeps_its_bytes_and_a_stream_goes_on
    client, fake = serve(sandbox("running"), job("running"), job("running", encoding: "base64", stdout: "/w==", next: "3.0"),
                         job("running", next: "3.0"), job("finished", stdout: "a", stderr: "é", next: "4.2"),
                         job("finished", stdout: "b", next: "5.2"), job("finished", next: "5.2"))
    chunks = client.sandboxes.get("s").exec("cmd", wait: false).stream(after: "2.0").to_a
    # A finished command can have more output than one answer holds.
    assert_equal ["\xFF".b, "a", "b"], chunks.map(&:stdout_raw)
    assert_equal ["", "é", ""], chunks.map(&:stderr)
    assert_equal %w[2.0 3.0 3.0 4.2 5.2].map { "GET /v2/sandboxes/s/jobs/j/logs?after=#{_1}&wait_seconds=20" }, fake.lines.drop(2)
  end

  def test_update_sends_only_what_changes
    client, fake = serve(sandbox("running"), sandbox("running", idle_timeout_seconds: 0))
    box = client.sandboxes.get("s").update(idle_timeout_seconds: 0)
    assert_equal 0, box.status["idle_timeout_seconds"]
    assert_equal ["PATCH /v2/sandboxes/s", { "idle_timeout_seconds" => 0 }], [fake.lines[1], fake.seen[1].json]
  end

  def test_list_reads_every_page_and_passes_the_filters_on
    client, fake = serve([200, { sandboxes: [sandbox("running", sandbox: "a")[1]], next_cursor: "more" }],
                         [200, { sandboxes: [sandbox("paused", sandbox: "b")[1]], next_cursor: nil }])
    boxes = client.sandboxes.list(state: %w[running paused], labels: { team: "web", env: "test" })
    assert_equal [%w[a running], %w[b paused]], (boxes.map { [_1.id, _1.state] })
    filters = { "state" => "running,paused", "limit" => "200", "label" => "team:web,env:test" }
    assert_equal [filters, filters.merge("cursor" => "more")], fake.seen.map(&:query)
  end

  def test_a_snapshot_waits_for_the_stop_and_for_the_copy
    uploads = 9
    client, fake = serve do |r|
      next sandbox("stopped") if r.path == "/v2/runs/r"
      next sandbox(r.method == "GET" ? "running" : "stopping") unless r.path.end_with?("/snapshots")

      (uploads -= 1) >= 0 ? refusal(409, "snapshot_uploading", retry_after_seconds: 1) : [200, { snapshot: "base", state: "ready" }]
    end
    stopping = client.sandboxes.get("s").stop(wait: false)
    assert_equal "ready", stopping.snapshot("base", idempotency_key: "pin")["state"]
    assert_equal [[{ "snapshot" => "base", "source_run" => "r" }, "pin"]], (fake.seen.drop(3).map { [_1.json, _1.key] }).uniq
    uploads = 1000
    assert_raises(Heaven::SandboxTimeout) { stopping.snapshot("slow", timeout: 20) }
  end

  def test_files_transfers_and_previews_keep_their_bytes_and_fields
    client, fake = serve(sandbox("running"), [200, { bytes: 1 }], [200, "\0hi"], [200, { run: "r", size: 2, offset: 2, data: "/wA=" }],
                         [200, { name: "p", port: 3000, visibility: "link", revision: 1, active: true, pending: false }],
                         [200, { withdrawn: true, pending: false }])
    box = client.sandboxes.get("s")
    path = "/a b&path=/etc?x#y"
    assert_equal 1, box.write_file(path, "\xFF")
    assert_equal ["\xFF".b, { "path" => path }, "application/octet-stream"],
                 [fake.seen[1].body, fake.seen[1].query, fake.seen[1].headers["content-type"]]
    assert_equal "\0hi", box.read_file(path)
    step = { "id" => "t", "direction" => "download", "step" => "chunk", "path" => "/work/a" }
    assert_equal "\xFF\0".b, box.transfer(step, run: "r", data: "\1")["data"]
    assert_equal({ "transfer" => step, "run" => "r", "data" => "AQ==" }, fake.seen[3].json)
    preview = box.preview(3000, visibility: "link", expires_in_seconds: 60)
    assert_equal({ "port" => 3000, "visibility" => "link", "expires_in_seconds" => 60 }, fake.seen[4].json)
    assert box.withdraw(preview["name"], preview["revision"])
    assert_equal "POST /v2/sandboxes/s/previews/withdraw", fake.lines[5]
  end

  def test_a_preview_of_an_older_heaven_without_origin_gets_it_from_its_url
    old = { "name" => "p", "port" => 3000, "revision" => 1, "active" => true, "pending" => false }
    app = "https://p-3000.example.test"
    { { "visibility" => "public", "url" => "#{app}/" } => app,
      { "visibility" => "link", "url" => "#{app}/?ticket=t" } => app,
      { "visibility" => "private", "url" => "https://heaven.example.test/open?host=p-3000.example.test&x=1" } => app,
      { "visibility" => "private", "url" => "https://heaven.example.test/open" } => nil,
      { "visibility" => "public" } => nil, # not ready yet
      { "visibility" => "public", "url" => "https://other.example.test/", "origin" => app } => app }.each do |more, origin|
      answer = old.merge(more)
      client, = serve(sandbox("running"), [200, answer], [200, { previews: [answer], pending: false }])
      box = client.sandboxes.get("s")
      expected = answer.merge({ "origin" => origin }.compact)
      assert_equal [expected, [expected]], [box.preview(3000), box.previews], more.inspect
    end
  end

  # How a program can come by a sandbox that another one is just creating.
  LOOKUPS = {
    "list" => [->(api) { api.list(state: "queued").first }, ->(answer) { [200, { sandboxes: [answer[1]], next_cursor: nil }] }],
    "its name" => [->(api) { api.get("web") }, ->(answer) { answer }],
    "its ID" => [->(api) { api.get("s") }, ->(answer) { answer }],
    "get_or_create" => [->(api) { api.get_or_create("web").first }, ->(answer) { answer }]
  }.freeze

  # The sandbox of a lookup that has no run yet, and what is asked after it.
  def without_a_run(name, *answers)
    look, wrap = LOOKUPS.fetch(name)
    client, fake = serve(wrap[sandbox("queued", run: nil)], *answers)
    box = look[client.sandboxes]
    assert_equal ["s", "queued", nil], [box.id, box.state, box.run], name
    fake.seen.clear
    [box, fake]
  end

  def test_a_sandbox_without_a_run_is_read_by_its_id_until_it_has_one
    LOOKUPS.each_key do |name|
      box, fake = without_a_run(name, sandbox("queued", run: nil), sandbox("starting", run: "r1"), sandbox("starting", run: "r1"),
                                sandbox("running", run: "r1"))
      done = box.wait(timeout: 60)
      assert_equal %w[s running r1], [done.id, done.state, done.run], name
      # Its name can go to another sandbox, and its run stays the first one.
      assert_equal (["GET /v2/sandboxes/s?wait_seconds=20"] * 2) + (["GET /v2/runs/r1?wait_seconds=20"] * 2), fake.lines, name
      assert_equal [0, 0.25, 0.5, 0.75], fake.seen.map { _1.at - 1000 }, name
      TestClock.time = 1000.0
    end

    # It can end before it has one.
    box, = without_a_run("list", sandbox("deleted", run: nil))
    assert_equal ["deleted", nil], box.wait.then { [_1.state, _1.run] }
  end

  def test_a_wait_without_a_run_ends_as_any_other_and_changes_nothing
    box, fake = without_a_run("list", *[sandbox("queued", run: nil)] * 13, sandbox("running", run: "r1"))
    error = assert_raises(Heaven::SandboxTimeout) { box.wait(timeout: 3) }
    assert_equal ["s", "queued", nil, 3.0], [error.handle.id, error.handle.state, error.handle.run, TestClock.now - 1000]
    refute_match(/deleted/, error.message)
    assert_equal ["/v2/sandboxes/s", "GET"], [fake.seen.map(&:path).uniq, fake.seen.map(&:method).uniq].flatten
    assert_equal %w[2 1], fake.seen.filter_map { _1.query["wait_seconds"] }.uniq
    assert_equal "running", error.handle.wait.state

    [refusal(403, "permission_missing", permission: "status"), refusal(404, "not_found")].each do |refused|
      box, fake = without_a_run("its name", refused)
      assert_fails(code: refused[1][:error][:code], status: refused[0], run: nil, outcome_unknown?: false) { box.wait }
      assert_equal ["GET /v2/sandboxes/s?wait_seconds=20"], fake.lines
    end

    # The caller stops the thread, as Timeout.timeout does.
    arrived = Queue.new
    client, fake = serve do |r|
      arrived.push(true) && sleep if r.query["wait_seconds"]
      sandbox("queued", run: nil)
    end
    box = client.sandboxes.get("web")
    thread = Thread.new { box.wait }
    thread.report_on_exception = false
    arrived.pop
    thread.raise(Timeout::Error, "stopped")
    assert_raises(Timeout::Error) { thread.join }
    assert_equal ["GET /v2/sandboxes/web", "GET /v2/sandboxes/s?wait_seconds=20"], fake.lines
  end

  # The answer that makes a sandbox names its run. One that does not is no
  # success to wait for.
  def test_a_create_or_fork_without_a_run_is_not_waited_for
    lost = sandbox("queued", sandbox: "new", run: nil)
    message = "Heaven's answer does not say which run of sandbox new to wait for."
    { "create" => ->(api, _, **o) { api.create("web", **o) }, "fork" => ->(_, box, **o) { box.fork("web", **o) },
      "get_or_create" => ->(api, _, **o) { api.get_or_create("web", **o) } }.each do |name, call|
      [{ idempotency_key: "k" }, {}].each do |options|
        client, fake = serve do |r|
          next refusal(404, "not_found") if r.line == "GET /v2/sandboxes/web"
          next sandbox("stopped") if r.line == "GET /v2/sandboxes/s"

          r.method == "POST" ? lost : sandbox(r.method == "DELETE" ? "deleted" : "running", sandbox: "new")
        end
        box = client.sandboxes.get("s")
        fake.seen.clear
        error = assert_fails(code: "no_answer", outcome_unknown?: true) { call.call(client.sandboxes, box, **options) }
        assert error.message.start_with?(message), error.message
        assert_equal "new", error.handle.id, name
        # The key finds what was made, also one that the SDK chose. Until then nothing is deleted.
        post, *more = fake.seen.reject { _1.method == "GET" }
        assert_equal [post.headers["idempotency-key"], []], [error.idempotency_key, more.map(&:line)], "#{name} #{options}"
        assert_equal "k", error.idempotency_key if options.any?
        assert_includes error.message, "with idempotency key #{error.idempotency_key} to find out"

        # Without a wait, its ID is all it takes.
        call.call(client.sandboxes, box, wait: false, **options)
      end
    end
  end

  def test_a_name_that_could_change_the_address_is_refused_before_anything_is_sent
    client, fake = serve(sandbox("running"))
    api = client.sandboxes
    box = api.get("s")
    ["", "../x", "a/b", "..", "https://evil.example", "a?b", "a#b", "a%2fb", "é", "x" * 65, "a\n"].each do |bad|
      [-> { api.get(bad) }, -> { api.get_run(bad) }, -> { api.delete_snapshot(bad) }, -> { box.result(bad) },
       -> { box.logs(bad) }, -> { box.exec("true", idempotency_key: bad) }].each do |call|
        assert_raises(ArgumentError, bad, &call)
      end
    end
    assert_equal 1, fake.seen.size
  end
end
