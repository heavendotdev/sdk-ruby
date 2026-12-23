# frozen_string_literal: true

require "open3"
require "timeout"
require_relative "test_helper"

# Finding a sandbox or a command again, and programs that get exact
# arguments.
class ReconnectTest < HeavenTest
  def test_get_or_create_leaves_a_sandbox_that_is_there_as_it_is
    %w[running paused stopped starting].each do |state|
      client, fake = serve(sandbox(state))
      box, created = client.sandboxes.get_or_create("web", size: "large")
      assert_equal ["s", state, false], [box.id, box.state, created]
      assert_equal ["GET /v2/sandboxes/web"], fake.lines
    end
  end

  def test_get_or_create_creates_only_what_is_not_there
    client, fake = serve(refusal(404, "not_found"), sandbox("queued"), sandbox("running"))
    box, created = client.sandboxes.get_or_create("web", size: "small", idempotency_key: "k")
    assert_equal ["running", true], [box.state, created]
    assert_equal ["GET /v2/sandboxes/web", "POST /v2/sandboxes", "GET /v2/runs/r?wait_seconds=20"], fake.lines
    assert_equal [{ "name" => "web", "size" => "small" }, "k"], [fake.seen[1].json, fake.seen[1].key]

    client, fake = serve(refusal(403, "permission_missing", permission: "status"))
    assert_fails(code: "permission_missing", permission: "status") { client.sandboxes.get_or_create("web") }
    assert_equal 1, fake.seen.size
  end

  def test_get_or_create_looks_once_more_when_another_program_was_first
    missing = refusal(404, "not_found")
    taken = refusal(409, "name_taken")
    client, fake = serve(missing, taken, sandbox("starting"))
    box, created = client.sandboxes.get_or_create("web")
    assert_equal ["starting", false], [box.state, created]
    assert_equal ["GET /v2/sandboxes/web", "POST /v2/sandboxes", "GET /v2/sandboxes/web"], fake.lines

    # The name belongs to a snapshot, or its sandbox is gone again.
    client, fake = serve(missing, taken, missing)
    assert_fails(code: "name_taken", status: 409) { client.sandboxes.get_or_create("web") }
    assert_equal 3, fake.seen.size

    # A plain create stays strict.
    client, fake = serve(taken)
    assert_fails(code: "name_taken") { client.sandboxes.create("web") }
    assert_equal 1, fake.seen.size
  end

  def test_get_or_create_takes_a_name_and_never_the_id_of_another_sandbox
    # Heaven finds a sandbox by its ID too, also one that is deleted.
    { [] => "running", [refusal(404, "not_found"), refusal(409, "name_taken")] => "deleted" }.each do |before, state|
      client, fake = serve(*before, sandbox(state, sandbox: "sb_1", name: "web"))
      error = assert_raises(ArgumentError) { client.sandboxes.get_or_create("sb_1", size: "small") }
      assert_equal '"sb_1" is the ID of sandbox "web", not a name. Read it with get. Nothing was created.', error.message
      assert_equal before.size + 1, fake.seen.size
    end

    # A name can look like an ID.
    ["a", "sb-1", "f3b0c44298fc1c149afbf4c8996fb924", "a#{"-9" * 31}"].each do |name|
      client, = serve(sandbox("running", name: name))
      assert_equal [name, false], client.sandboxes.get_or_create(name).then { |box, created| [box.name, created] }
    end
  end

  # A project where a create makes a sandbox that stays queued. The block can
  # answer a request first.
  def queueing
    made = false
    serve do |r|
      special = yield r if block_given?
      next special if special
      next sandbox("deleted") if r.method == "DELETE"
      next refusal(404, "not_found") if r.path == "/v2/sandboxes/web" && !made

      made = true if r.method == "POST"
      sandbox("queued")
    end
  end

  def test_get_or_create_never_deletes_the_sandbox_that_it_created
    client, fake = queueing
    error = assert_raises(Heaven::SandboxTimeout) { client.sandboxes.get_or_create("web", timeout: 3) }
    assert_match(/Sandbox s was created and is kept, so it can still start, run and cost money\./, error.message)
    assert_equal %w[s queued], [error.handle.id, error.handle.state]
    assert_empty fake.lines.grep(/DELETE/)

    client, fake = queueing { |r| refusal(403, "forbidden") if r.path.start_with?("/v2/runs/") }
    error = assert_fails(code: "forbidden", run: "r") { client.sandboxes.get_or_create("web") }
    assert_equal "s", error.handle.id
    assert_match(/Sandbox s was created and is kept/, error.message)
    assert_empty fake.lines.grep(/DELETE/)

    client, fake = queueing { |r| sandbox("failed") if r.path.start_with?("/v2/runs/") }
    assert_equal "s", assert_fails(Heaven::SandboxFailed, state: "failed") { client.sandboxes.get_or_create("web") }.handle.id
    assert_empty fake.lines.grep(/DELETE/)

    client, fake = queueing
    box, created = client.sandboxes.get_or_create("web", wait: false)
    assert_equal ["queued", true], [box.state, created]
    assert_equal ["GET /v2/sandboxes/web", "POST /v2/sandboxes"], fake.lines
  end

  def test_a_creator_that_is_stopped_leaves_the_sandbox_to_a_second_client
    # The first one is stopped while its create is under way, or while it
    # waits for the start.
    { "the create" => ->(r) { r.method == "POST" }, "the wait" => ->(r) { r.path.start_with?("/v2/runs/") } }.each do |where, held|
      arrived = Queue.new
      release = Queue.new
      hold = true
      first, fake = queueing do |r|
        if hold && held.call(r)
          hold = false
          arrived << true
          release.pop
        end
        nil
      end
      second = Heaven::Client.new(api_key: "other-key", base_url: fake.url)
      thread = Thread.new { first.sandboxes.get_or_create("web") }
      thread.report_on_exception = false
      arrived.pop
      thread.raise(Timeout::Error, "stopped")
      assert_raises(Timeout::Error, where) { thread.join }
      release << true
      sleep 0.05 # The stand-in goes on with the create that it has.
      box, created = second.sandboxes.get_or_create("web")
      assert_equal ["s", "queued", false], [box.id, box.state, created], where
      assert_equal ["POST /v2/sandboxes"], fake.lines.grep_v(/\AGET/), where
    end
  end

  def test_a_command_is_found_again_from_its_reference_and_goes_on_after_what_was_used
    client, = serve(sandbox("running"), job("running"), job("running", stdout: "one", next: "3"))
    job = client.sandboxes.get("s").exec("make", wait: false)
    used = job.stream.first
    saved = JSON.generate(job.reference(after: used.next))
    assert_equal({ "sandbox" => "s", "job" => "j", "after" => "3" }, JSON.parse(saved))
    assert_equal({ "sandbox" => "s", "job" => "j" }, job.reference)

    [saved, JSON.parse(saved), { sandbox: "s", job: "j", after: "3" }].each do |reference|
      client, fake = serve(job("running", stdout: "one", next: "3"),
                           job("finished", stdout: "two", stderr: "err", next: "9"), job("finished", next: "9"),
                           job("finished", stdout: "onetwo", stderr: "err", exit_code: 4))
      again = client.sandboxes.reconnect(reference)
      assert_equal [%w[two err]], (again.stream.map { [_1.stdout, _1.stderr] })
      done = again.wait
      assert_equal ["onetwo", "err", 4, "s"], [done.stdout, done.stderr, done.exit_code, done.sandbox_id]
      assert_equal ["GET /v2/sandboxes/s/jobs/j", "GET /v2/sandboxes/s/jobs/j/logs?after=3&wait_seconds=20",
                    "GET /v2/sandboxes/s/jobs/j/logs?after=9&wait_seconds=20", "GET /v2/sandboxes/s/jobs/j?wait_seconds=20"], fake.lines
    end
  end

  def test_a_key_that_may_only_read_results_goes_on_with_a_command
    calls = 0
    client, fake = serve do |r|
      next refusal(403, "permission_missing", permission: "status") if r.path == "/v2/sandboxes/s" || !r.path.include?("/jobs/")
      next refusal(403, "permission_missing", permission: "exec") if r.method == "POST"

      r.path.end_with?("/logs") ? job("finished", stdout: r.query["after"] == "3" ? "two" : "", next: "6") : job((calls += 1) == 1 ? "running" : "finished", stdout: "onetwo")
    end
    api = client.sandboxes
    # The sandbox of a name can change, but not the one of the command.
    job = api.reconnect(sandbox: "web", job: "j", after: "3")
    assert_equal ["s", { "sandbox" => "s", "job" => "j", "after" => "6" }], [job.sandbox_id, job.reference(after: "6")]
    chunks = job.stream.to_a
    done = job.wait
    assert_equal [["two"], "onetwo", 0], [chunks.map(&:stdout), done.stdout, done.exit_code]
    assert_equal ["GET /v2/sandboxes/web/jobs/j", "GET /v2/sandboxes/s/jobs/j/logs?after=3&wait_seconds=20",
                  "GET /v2/sandboxes/s/jobs/j/logs?after=6&wait_seconds=20", "GET /v2/sandboxes/s/jobs/j?wait_seconds=20"], fake.lines

    # Nothing about the sandbox is made up, or read without being asked for.
    [job, *chunks, done].each do |one|
      assert_equal "s", one.sandbox_id
      assert_match(/api\.get\(job\.sandbox_id\)/, assert_fails(code: "invalid_request", job: "j") { one.sandbox }.message)
    end
    assert_equal 4, fake.seen.size
    assert_fails(code: "permission_missing", permission: "status") { api.get(job.sandbox_id) }

    # Changing the command needs more, and names it.
    assert_fails(code: "permission_missing", permission: "exec") { done.cancel }
    assert_fails(code: "permission_missing", permission: "exec", job: "j") { done.write_stdin("x", at: 0) }
    assert_equal ["POST /v2/sandboxes/s/jobs/j/cancel", "POST /v2/sandboxes/s/jobs/j/input"], fake.lines.last(2)
  end

  def test_a_failed_handoff_names_the_command_and_guesses_no_sandbox
    client, fake = serve(refusal(403, "permission_missing", permission: "result"))
    assert_fails(code: "permission_missing", permission: "result", job: "j") { client.sandboxes.reconnect(sandbox: "s", job: "j") }
    assert_equal ["GET /v2/sandboxes/s/jobs/j"], fake.lines

    client, = serve([200, job("running")[1].except(:sandbox)])
    assert_raises(KeyError) { client.sandboxes.reconnect(sandbox: "web", job: "j") }
  end

  def test_a_command_that_was_started_or_read_with_its_sandbox_keeps_it
    client, fake = serve do |r|
      if r.path.include?("/jobs/") then job(r.method == "POST" ? "cancelled" : "finished", stdout: "a", exit_code: 0)
      else r.path.end_with?("/exec") ? job("running") : sandbox("running")
      end
    end
    box = client.sandboxes.get("web")
    started = box.exec("make", wait: false)
    [started, started.wait, started.stream.first, started.cancel, box.result("j"), box.logs("j")].each do |job|
      assert_same box, job.sandbox
      assert_equal "s", job.sandbox_id
    end
    assert_equal 1, fake.lines.count("GET /v2/sandboxes/web")
  end

  def test_a_reference_has_ids_and_a_cursor_and_nothing_else
    client, fake = serve
    api = client.sandboxes
    [nil, "{", "[]", {}, { sandbox: "s" }, { job: "j" }, { sandbox: "s", job: "../j" }, { sandbox: "s/x", job: "j" },
     { sandbox: "s", job: "j", after: 3 }, { sandbox: "s", job: "j", after: false }, { sandbox: "s", job: "j", base_url: "https://evil.example" },
     { sandbox: "s", job: "j", api_key: "k" }].each do |bad|
      assert_raises(ArgumentError, bad.inspect) { api.reconnect(bad) }
    end
    assert_empty fake.seen
  end

  ARGUMENTS = [["ls"], ["printf", "", " ", "a b"], ["x", "$HOME `id` $(id)", "a'b", "'", "''", "\\", "\\'", "\"", "*", "~", "!", "#", "a\nb\n"],
               ["x", "-n", "--", "&&", "|", ";", ">", "{a,b}", "[a]", "é", "\t", "FOO=bar"], ["FOO=bar", "x"], ["if"], ["a b", "c"]].freeze

  def test_bash_gives_a_program_exactly_the_arguments_of_exec_argv
    client, fake = serve { |r| r.method == "GET" ? sandbox("running") : job("finished") }
    box = client.sandboxes.get("s")
    ARGUMENTS.each do |argv|
      fake.seen.clear
      assert_equal 0, box.exec_argv(argv, cwd: "/work/app", env: { "CI" => "1" }).exit_code
      sent = fake.seen[0].json
      assert_equal ["/work/app", { "CI" => "1" }, 1], sent.values_at("cwd", "env", "wait_seconds")
      # A real bash, with a function for the program that shows what it gets.
      out, status = Open3.capture2("bash", "-c", "set -f; show() { printf '%s\\0' \"$@\"; }; show #{sent['command']}")
      assert status.success?
      assert_equal argv.map(&:b), out.b.split("\0", -1)[0...-1], argv.inspect
    end
    # Quoted, the first one is a program too, and never a keyword of bash.
    _, err, status = Open3.capture3("bash", "-c", "'if'")
    assert_equal [127, true], [status.exitstatus, err.include?("not found")]
  end

  def test_exec_argv_refuses_what_bash_cannot_pass_on
    client, fake = serve(sandbox("running"))
    box = client.sandboxes.get("s")
    [[], "ls -la", nil, ["ls", nil], ["ls", 5], ["ls", "a\0b"], ["ls\0"], ["ls", "\xFF"], ["ls", "\xFF".b]].each do |bad|
      assert_raises(ArgumentError, bad.inspect) { box.exec_argv(bad) }
    end
    assert_equal 1, fake.seen.size
  end
end
