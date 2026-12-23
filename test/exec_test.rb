# frozen_string_literal: true

require_relative "test_helper"

# What a command gets, how its output arrives, and the options of the
# changes that start a sandbox.
class ExecTest < HeavenTest
  def test_a_command_gets_its_folder_variables_and_input_as_text_or_bytes
    client, fake = serve { |r| r.path == "/v2/sandboxes/s" ? sandbox("running") : job("finished") }
    box = client.sandboxes.get("s")
    box.exec("make", cwd: "/work/app", env: { CI: "1" }, stdin: "héllo\n")
    box.exec("cat", stdin: "\xFF\x00".b)
    box.exec("cat", stdin: "\xFF".dup.force_encoding("UTF-8"))
    box.exec("cat", stdin: "", wait: false)
    assert_equal [{ "command" => "make", "cwd" => "/work/app", "env" => { "CI" => "1" }, "stdin" => "héllo\n", "wait_seconds" => 1 },
                  { "command" => "cat", "stdin" => "/wA=", "encoding" => "base64", "wait_seconds" => 1 },
                  { "command" => "cat", "stdin" => "/w==", "encoding" => "base64", "wait_seconds" => 1 },
                  { "command" => "cat", "stdin" => "" }], fake.seen.drop(1).map(&:json)
  end

  def test_live_output_outlasts_a_lost_connection_with_nothing_missing_doubled_or_run_twice
    output = "héllo wörld".b
    lost = 30
    client, fake = serve do |r|
      next sandbox("running") if r.path == "/v2/sandboxes/s"
      next job("running") if r.method == "POST"

      at = r.query.fetch("after", "0").split(".").first.to_i
      next :drop if at == 4 && (lost -= 1).positive?

      part = output.byteslice(at, 2) # through the middle of a character
      job(at + 2 < output.bytesize ? "running" : "finished", encoding: "base64", next: "#{at + part.bytesize}.0",
                                                             stdout: [part].pack("m0"), stdout_bytes: output.bytesize, exit_code: 3)
    end
    live = []
    result = client.sandboxes.get("s").exec("make", cwd: "/work/app", env: { "CI" => "1" }, stdin: "\xFF".b,
                                                    on_stdout: ->(text) { live << text })
    assert_equal ["héllo wörld", "héllo wörld", 3], [live.join, result.stdout, result.exit_code]
    assert_equal [{ "command" => "make", "cwd" => "/work/app", "env" => { "CI" => "1" }, "stdin" => "/w==", "encoding" => "base64" }],
                 fake.seen.select { _1.method == "POST" }.map(&:json)
    assert(live.all?(&:valid_encoding?))

    # It gives up in the end and names the command.
    client, = serve { |r| r.path.end_with?("/logs") ? :drop : r.method == "GET" ? sandbox("running") : job("running") }
    box = client.sandboxes.get("s")
    began = TestClock.now
    assert_fails(code: "no_answer", job: "j") { box.exec("make", on_stdout: ->(_) {}) }
    assert_operator TestClock.now - began, :>=, 300
    assert_raises(ArgumentError) { box.exec("make", wait: false, on_stdout: ->(_) {}) }
  end

  def test_a_callback_that_raises_ends_the_wait_and_leaves_the_command_running
    client, fake = serve do |r|
      next sandbox("running") if r.method == "GET" && !r.path.include?("/jobs/")
      next job("running") if r.method == "POST"

      job("running", stdout: "x", next: "1.0")
    end
    box = client.sandboxes.get("s")
    assert_raises(IOError) { box.exec("make", on_stderr: ->(_) {}, on_stdout: ->(_) { raise IOError, "full" }) }
    assert_equal ["POST /v2/sandboxes/s/exec"], fake.lines.grep(/\APOST/)
  end

  def test_a_long_output_is_read_whole_and_a_cancelled_command_is_no_error
    client, fake = serve(sandbox("running"), job("finished", stdout: "a[...]d", truncated: true),
                         job("finished", stdout: "ab", next: "2", stdout_bytes: 9),
                         job("finished", stdout: "cdefghi", next: "9", stdout_bytes: 9),
                         job("running"), job("running"), job("cancelled"))
    box = client.sandboxes.get("s")
    result = box.exec("make")
    assert_equal ["abcdefghi", false], [result.stdout, result.truncated]
    assert_equal ["GET /v2/sandboxes/s/jobs/j/logs?wait_seconds=20", "GET /v2/sandboxes/s/jobs/j/logs?after=2&wait_seconds=20"],
                 fake.lines[2..3]
    assert_equal "cancelled", box.exec("sleep 9", wait: false).cancel(force: true).state
    assert_equal ["POST /v2/sandboxes/s/jobs/j/cancel", "GET /v2/sandboxes/s/jobs/j?wait_seconds=20"], fake.lines.drop(5)
    assert_equal({ "force" => true, "wait_seconds" => 20 }, fake.seen[5].json)
  end

  def test_a_long_output_whose_middle_is_gone_says_so
    client, = serve(sandbox("running"), job("finished", stdout: "al", truncated: true, stdout_bytes: 12),
                    job("finished", stdout: "abc", next: "3", stdout_bytes: 12), job("finished", stdout: "jkl", next: "12", stdout_bytes: 12),
                    job("finished", next: "12", stdout_bytes: 12))
    result = client.sandboxes.get("s").exec("make")
    assert_equal ["abcjkl", true], [result.stdout, result.truncated]
  end

  def test_a_long_output_that_cannot_be_read_again_keeps_what_the_result_has
    client, = serve(sandbox("running"), job("finished", stdout: "a[...]d", truncated: true), refusal(403, "permission_missing"))
    result = client.sandboxes.get("s").exec("make")
    assert_equal ["a[...]d", true, 0], [result.stdout, result.truncated, result.exit_code]
  end

  def test_starts_and_forks_send_their_timers_labels_and_queue_deadline
    client, fake = serve do |r|
      r.path == "/v2/sandboxes/s" ? sandbox("stopped") : sandbox("running", sandbox: r.path.end_with?("fork") ? "c" : "s")
    end
    api = client.sandboxes
    box = api.get("s")
    api.create(queue_timeout_seconds: 600)
    box.start(idle_timeout_seconds: 60, queue_timeout_seconds: 30)
    box.resume(idle_timeout_seconds: 0, stop_after_seconds: 5, queue_timeout_seconds: 86_400)
    box.fork("copy", labels: { "run" => "7", try: "2" }, idle_timeout_seconds: 9, queue_timeout_seconds: 1)
    box.fork(labels: {})
    box.fork
    sent = fake.seen.select { _1.method == "POST" }.map { [_1.path.split("/").last, _1.json] }
    assert_equal [["sandboxes", { "queue_timeout_seconds" => 600 }],
                  ["start", { "idle_timeout_seconds" => 60, "queue_timeout_seconds" => 30 }],
                  ["resume", { "idle_timeout_seconds" => 0, "stop_after_seconds" => 5, "queue_timeout_seconds" => 86_400 }],
                  ["fork", { "name" => "copy", "labels" => { "run" => "7", "try" => "2" }, "idle_timeout_seconds" => 9,
                             "queue_timeout_seconds" => 1, "source_run" => "r" }],
                  # {} is a choice: no labels at all.
                  ["fork", { "labels" => {}, "source_run" => "r" }],
                  ["fork", { "source_run" => "r" }]], sent
  end

  def test_a_wait_that_ends_says_what_heaven_last_reported
    client, = serve { sandbox("queued", reason: { code: "waiting_for_capacity", message: "Heaven has no room." }) }
    error = assert_raises(Heaven::SandboxTimeout) { client.sandboxes.create(wait: false).wait(timeout: 2) }
    assert_match(/Call wait on this error's handle to go on waiting\. Last reported: Heaven has no room\.\z/, error.message)
  end

  def test_a_file_that_is_too_large_is_refused_before_it_is_sent
    client, fake = serve(sandbox("running"))
    box = client.sandboxes.get("s")
    error = assert_fails(code: "too_large") { box.write_file("/work/big", "x" * ((1024 * 1024) + 1)) }
    assert_match(/copy it with upload/, error.message)
    assert_equal 1, fake.seen.size
  end
end
