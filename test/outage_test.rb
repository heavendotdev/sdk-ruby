# frozen_string_literal: true

require "timeout"
require_relative "test_helper"

# Heaven accepts a change and then does not answer for a while, as during a
# release. The SDK goes on with the same sandbox or command, sends nothing
# twice and deletes nothing that it should keep.
class OutageTest < HeavenTest
  # Reads after the first change get +gone+ for +seconds+ of the test
  # clock. Everything else is answered by the block, which gets the request
  # and when the outage began.
  def outage(seconds, gone, &later)
    began = nil
    serve do |r|
      reply = later.call(r, began)
      began ||= TestClock.now if r.method == "POST"
      next reply if r.method != "GET" || r.path == "/v2/sandboxes/s" || began.nil? || TestClock.now - began >= seconds

      gone
    end
  end

  STARTS = {
    "create" => [nil, ->(api, _) { api.create("web") }, "POST /v2/sandboxes"],
    "fork" => ["stopped", ->(_, box) { box.fork("copy") }, "POST /v2/sandboxes/s/fork"],
    "start" => ["stopped", ->(_, box) { box.start }, "POST /v2/sandboxes/s/start"],
    "resume" => ["paused", ->(_, box) { box.resume }, "POST /v2/sandboxes/s/resume"]
  }.freeze

  def test_a_start_outlasts_eight_seconds_without_answers_with_no_second_start_and_no_delete
    { "a proxy page" => [503, "<html>Service unavailable</html>"], "a lost connection" => :drop,
      "a refusal to come back later" => refusal(503, "unavailable", retry_after_seconds: 1) }.each do |why, gone|
      STARTS.each do |action, (before, start, line)|
        client, fake = outage(8, gone) do |r, began|
          if r.path == "/v2/sandboxes/s" then sandbox(before)
          elsif r.method == "POST" then sandbox("queued")
          else sandbox(began && TestClock.now - began >= 8.5 ? "running" : "starting")
          end
        end
        api = client.sandboxes
        box = before && api.get("s")
        sent = TestClock.now
        done = start[api, box]
        assert_equal %w[s running], [done.id, done.state], "#{action} after #{why}"
        assert_operator TestClock.now - sent, :>=, 8, why
        assert_equal [line], fake.lines.grep(/\APOST/), "#{action} after #{why}"
        assert_empty fake.lines.grep(/\ADELETE/), "#{action} after #{why}"
      end
    end
  end

  def test_a_wait_ends_after_five_minutes_without_answers_and_names_the_run
    client, fake = outage(Float::INFINITY, [503, "<html>Down</html>"]) do |r, _|
      r.method == "DELETE" ? sandbox("deleted") : sandbox(r.path == "/v2/sandboxes/s" ? "stopped" : "queued")
    end
    sent = TestClock.now
    error = assert_fails(code: "no_answer", run: "r") { client.sandboxes.create(timeout: 900) }
    assert_includes 300..330, TestClock.now - sent
    assert_match(/HTTP 503 came back without an answer/, error.message)
    # Nobody has the sandbox, so it cannot be left to cost money.
    assert_equal ["POST /v2/sandboxes", "DELETE /v2/sandboxes/s"], fake.lines.grep(/\A(POST|DELETE)/)

    # A start keeps its sandbox. The error says which run to read later.
    fake.seen.clear
    box = client.sandboxes.get("s")
    assert_fails(code: "no_answer", run: "r") { box.start(timeout: 900) }
    assert_empty fake.lines.grep(/\ADELETE/)
  end

  def test_a_real_timeout_during_an_outage_ends_the_wait_and_deletes_the_new_sandbox
    client, fake = outage(Float::INFINITY, :drop) do |r, _|
      r.method == "DELETE" ? sandbox("deleted") : sandbox("queued")
    end
    sent = TestClock.now
    error = assert_raises(Heaven::SandboxTimeout) { client.sandboxes.create(timeout: 5) }
    assert_match(/so it was deleted/, error.message)
    assert_in_delta 5, TestClock.now - sent, 0.001
    assert_equal ["POST /v2/sandboxes", "DELETE /v2/sandboxes/s"], fake.lines.grep(/\A(POST|DELETE)/)
  end

  def test_detached_work_returns_at_once_and_can_be_waited_for_through_an_outage
    client, fake = outage(8, :drop) do |r, began|
      r.method == "POST" ? sandbox("queued") : sandbox(began && TestClock.now - began >= 8 ? "running" : "starting")
    end
    box = client.sandboxes.create(wait: false)
    assert_equal ["POST /v2/sandboxes"], fake.lines
    assert_equal "running", box.wait.state
    assert_empty fake.lines.grep(/\ADELETE/)
  end

  def test_a_command_and_its_stream_outlast_an_outage_and_run_once
    %i[exec stream].each do |how|
      client, fake = outage(8, [502, "<html>Bad gateway</html>"]) do |r, began|
        next sandbox("running") if r.path == "/v2/sandboxes/s"
        next job("running") if r.method == "POST"

        state = began && TestClock.now - began >= 8 ? "finished" : "running"
        job(state, stdout: r.query["after"] == "1" ? "" : "x", next: "1", stdout_bytes: 1)
      end
      box = client.sandboxes.get("s")
      sent = TestClock.now
      if how == :exec
        done = box.exec("make")
        assert_equal [0, "x"], [done.exit_code, done.stdout]
      else
        assert_equal ["x"], box.exec("make", wait: false).stream.map(&:stdout)
      end
      assert_operator TestClock.now - sent, :>=, 8, how
      assert_equal ["POST /v2/sandboxes/s/exec"], fake.lines.grep(/\APOST/), how
    end
  end

  def test_a_create_that_the_caller_stops_while_it_is_sent_is_deleted_once_its_answer_arrives
    arrived = Queue.new
    release = Queue.new
    client, fake = serve do |r|
      next sandbox("deleted") if r.method == "DELETE"

      arrived << true
      release.pop
      sandbox("queued")
    end
    thread = Thread.new { client.sandboxes.create }
    thread.report_on_exception = false
    arrived.pop
    thread.raise(Timeout::Error, "stopped")
    sleep 0.1
    release << true
    assert_raises(Timeout::Error) { thread.join }
    assert_equal ["POST /v2/sandboxes", "DELETE /v2/sandboxes/s"], fake.lines

    # A repeated request whose sandbox has work in it is left alone.
    client, fake = serve do
      arrived << true
      release.pop
      sandbox("running")
    end
    thread = Thread.new { client.sandboxes.create(idempotency_key: "mine") }
    thread.report_on_exception = false
    arrived.pop
    thread.raise(Timeout::Error, "stopped")
    sleep 0.1
    release << true
    assert_raises(Timeout::Error) { thread.join }
    assert_equal ["POST /v2/sandboxes"], fake.lines
  end
end
