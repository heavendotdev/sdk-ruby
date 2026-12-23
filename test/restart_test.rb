# frozen_string_literal: true

require_relative "test_helper"

# A sandbox that restarted from the inside, or whose node went silent, keeps
# its run. The SDK says so and does nothing else about it.
class RestartTest < HeavenTest
  AT = "2026-12-22T14:02:05Z"
  RESTARTED = { code: "restarted_inside", message: "It restarted from the inside." }.freeze
  SILENT = { code: "node_not_responding", message: "The node it runs on does not answer." }.freeze
  HUNG = { code: "not_responding", message: "It does not respond." }.freeze

  # Every read of a sandbox: by ID, in the list and by run.
  def reads(box)
    api = box.instance_variable_get(:@api)
    [api.get("s"), api.list.fetch(0), api.get_run("r")]
  end

  def serving(answer)
    serve { |r| r.path == "/v2/sandboxes" ? [200, { sandboxes: [answer[1]], next_cursor: nil }] : answer }
  end

  def test_a_heaven_that_does_not_say_and_one_that_says_null_have_no_restart
    [sandbox("running"), sandbox("running", restarted_at: nil)].each do |answer|
      client, = serving(answer)
      reads(client.sandboxes.get("s")).each do |box|
        assert_nil box.restarted_at
        assert_nil box.reason
        assert_equal "running", box.state
      end
    end
  end

  def test_a_restart_from_the_inside_shows_in_every_read
    client, fake = serving(sandbox("running", restarted_at: AT, reason: RESTARTED))
    reads(client.sandboxes.get("s")).each do |box|
      assert_equal [AT, "restarted_inside", "running"], [box.restarted_at, box.reason.code, box.state]
      assert_equal AT, box.status["restarted_at"]
    end
    assert_empty fake.lines.grep_v(/\AGET/)
  end

  def test_the_next_run_has_no_restart
    %w[start resume].each do |action|
      client, = serve(sandbox(action == "start" ? "stopped" : "paused", restarted_at: AT), sandbox("queued"),
                      sandbox("running", restarted_at: nil))
      box = client.sandboxes.get("s")
      assert_equal AT, box.restarted_at
      ran = action == "start" ? box.start : box.resume
      assert_equal ["running", nil, nil], [ran.state, ran.restarted_at, ran.reason], action
    end
  end

  def test_a_start_that_runs_with_a_warning_is_done_once_and_kept
    { "a restart" => [RESTARTED, AT], "a silent node" => [SILENT, nil], "a hung system" => [HUNG, nil] }.each do |why, (reason, at)|
      client, fake = serve do |r|
        next sandbox("deleted") if r.method == "DELETE"

        r.method == "POST" ? sandbox("queued") : sandbox("running", reason: reason, restarted_at: at)
      end
      box = client.sandboxes.create("web")
      assert_equal ["running", reason[:code], at], [box.state, box.reason.code, box.restarted_at], why
      assert_equal ["POST /v2/sandboxes"], fake.lines.grep_v(/\AGET/), why
      assert_equal 1000, TestClock.now, why
    end
  end

  def test_a_stop_goes_on_waiting_while_the_node_does_not_answer
    stopping = sandbox("stopping", reason: SILENT)
    client, fake = serve(sandbox("running", reason: SILENT), stopping, stopping, stopping, sandbox("stopped"))
    box = client.sandboxes.get("s")
    assert_equal "node_not_responding", box.reason.code
    stopped = box.stop
    assert_equal ["stopped", nil], [stopped.state, stopped.reason]
    assert_equal ["POST /v2/sandboxes/s/stop"], fake.lines.grep_v(/\AGET/)

    # A wait that ends first says what the stop waits for and sends nothing again.
    client, fake = serve { |r| r.method == "GET" && r.path == "/v2/sandboxes/s" ? sandbox("running", reason: SILENT) : stopping }
    error = assert_raises(Heaven::SandboxTimeout) { client.sandboxes.get("s").stop(timeout: 5) }
    assert_equal "node_not_responding", error.handle.reason.code
    assert_match(/Last reported: The node it runs on does not answer\./, error.message)
    assert_equal ["POST /v2/sandboxes/s/stop"], fake.lines.grep_v(/\AGET/)
  end
end
