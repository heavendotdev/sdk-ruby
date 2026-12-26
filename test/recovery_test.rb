# frozen_string_literal: true

require "timeout"
require_relative "test_helper"

# A change that Heaven accepted outlasts status reads that fail for a while.
# The same cases run in every SDK: eight seconds of errors, then the original
# sandbox, with no second change and no delete. An answer from Heaven itself,
# a wait that ends and a caller that stops are not outages.
class RecoveryTest < HeavenTest
  OUTAGES = {
    "Heaven restarting" => FakeHeaven.refusal(503, "unavailable", retry_after_seconds: 2),
    "a proxy's 502" => [502, "<html>Bad gateway</html>"],
    "a proxy's 500" => [500, "<html>Internal Server Error</html>"],
    "an empty 500" => [500, ""],
    "Cloudflare's unknown error" => [520, "<html>error code: 520</html>"],
    "Cloudflare timing out" => [524, "<html>A timeout occurred</html>"],
    "Cloudflare without Heaven" => [530, "<html>error code: 1033</html>"],
    "a lost connection" => :drop
  }.freeze

  # What each change sends, the state of the sandbox it starts from, and the
  # sandbox it ends in.
  CHANGES = {
    "create" => ["POST /v2/sandboxes", nil, "s", ->(api, _, **o) { api.create("web", **o) }],
    "start" => ["POST /v2/sandboxes/s/start", "stopped", "s", ->(_, box, **o) { box.start(**o) }],
    "resume" => ["POST /v2/sandboxes/s/resume", "paused", "s", ->(_, box, **o) { box.resume(**o) }],
    "fork" => ["POST /v2/sandboxes/s/fork", "stopped", "c", ->(_, box, **o) { box.fork("copy", **o) }]
  }.freeze
  NEW = %w[create fork].freeze

  # A Heaven that makes each change once per key, then answers status reads,
  # or every request, with +reply+ for +seconds+ after the first change. A
  # change that is not answered is still made. +reply+ may be a block that
  # gets the request.
  def outage(before, seconds: 8, reply: OUTAGES["Heaven restarting"], everything: false)
    @made = {}
    target = "s"
    serve do |r|
      @began ||= TestClock.now if r.method == "POST"
      down = @began && TestClock.now < @began + seconds && (everything || r.path.start_with?("/v2/runs/"))
      answer = if r.method == "DELETE" then sandbox("deleted", sandbox: target)
               elsif r.method == "POST"
                 target = r.path.end_with?("/fork") ? "c" : "s"
                 @made[r.key] ||= @made.size
                 sandbox("queued", sandbox: target, run: "r#{@made[r.key]}")
               elsif r.path.start_with?("/v2/runs/") then sandbox("running", sandbox: target, run: r.path.split("/").last)
               else sandbox(before || "running")
               end
      next answer unless down

      reply.respond_to?(:call) ? reply.call(r) : reply
    end
  end

  def start(change, **options)
    line, before, id, call = CHANGES.fetch(change)
    @began = nil
    client, fake = outage(before, **options)
    api = client.sandboxes
    box = before && api.get("s")
    fake.seen.clear
    [fake, line, id, ->(**o) { call.call(api, box, **o) }]
  end

  def changes(fake) = fake.lines.grep_v(/\AGET/)

  def assert_recovered(fake, line, id, result, what)
    assert_equal [id, "running", "r0"], [result.id, result.state, result.run], what
    assert_equal [line], changes(fake), what
    assert_equal 1, @made.size, what
    assert_operator fake.seen.last.at - @began, :>=, 8, what
  end

  def test_eight_seconds_of_failed_status_reads_end_in_the_original_sandbox
    CHANGES.each_key do |change|
      OUTAGES.each do |name, reply|
        fake, line, id, call = start(change, reply: reply)
        assert_recovered(fake, line, id, call.call, "#{change} through #{name}")
      end
    end
  end

  def test_a_detached_change_is_followed_through_the_outage_by_its_handle
    CHANGES.each_key do |change|
      fake, line, id, call = start(change, reply: OUTAGES["Cloudflare without Heaven"])
      accepted = call.call(wait: false)
      assert_equal "queued", accepted.state, change
      assert_equal [line], fake.lines, change
      assert_recovered(fake, line, id, accepted.wait, change)
    end
  end

  def test_a_wait_that_ends_during_the_outage_says_so_and_deletes_only_a_new_sandbox
    CHANGES.each_key do |change|
      fake, line, id, call = start(change, reply: OUTAGES["a proxy's 500"])
      error = assert_raises(Heaven::SandboxTimeout, change) { call.call(timeout: 3) }
      if NEW.include?(change)
        # Nobody got the new sandbox, so it must not start later.
        assert_match(/so it was deleted/, error.message, change)
        assert_equal [line, "DELETE /v2/sandboxes/#{id}"], changes(fake), change
      else
        assert_equal [line], changes(fake), change
        assert_recovered(fake, line, id, error.handle.wait, change)
      end
    end
  end

  def test_a_caller_that_stops_during_the_outage_deletes_only_a_new_sandbox
    CHANGES.each_key do |change|
      reading = Queue.new
      release = Queue.new
      held = lambda do |_|
        reading << true
        release.pop
        [520, "<html>error code: 520</html>"]
      end
      fake, line, id, call = start(change, reply: held)
      thread = Thread.new { call.call }
      thread.report_on_exception = false
      reading.pop
      thread.raise(Timeout::Error, "stopped")
      assert_raises(Timeout::Error, change) { thread.join }
      release << true
      deleted = NEW.include?(change) ? ["DELETE /v2/sandboxes/#{id}"] : []
      assert_equal [line, *deleted], changes(fake), change
      assert_equal 1, @made.size, change
    end
  end

  def test_a_change_whose_answer_was_lost_is_sent_again_with_its_key_and_made_once
    CHANGES.each_key do |change|
      fake, line, id, call = start(change, reply: :drop, seconds: 30, everything: true)
      @began = TestClock.now # Heaven is away from the start.
      error = assert_fails(code: "no_answer") { call.call }
      key = error.idempotency_key
      assert_match(/Send it again with idempotency key #{key}/, error.message)
      TestClock.time += 30
      result = call.call(idempotency_key: key)
      assert_equal [id, "running", "r0"], [result.id, result.state, result.run], change
      posts = fake.seen.select { _1.method == "POST" }
      assert_operator posts.size, :>, 2, change
      assert_equal [[line.split.last, key]], posts.map { [_1.path, _1.key] }.uniq, change
      assert_equal [1, []], [@made.size, fake.lines.grep(/\ADELETE/)], change
    end
  end

  def test_an_answer_from_heaven_during_the_wait_is_not_an_outage
    { "a missing permission" => refusal(403, "permission_missing", permission: "status"),
      "an error of Heaven's own" => refusal(500, "internal") }.each do |name, reply|
      CHANGES.each_key do |change|
        fake, line, id, call = start(change, reply: reply)
        code = reply[1][:error][:code]
        # Heaven answered, and the same read would be answered the same way.
        assert_fails(code: code, run: "r0") { call.call }
        assert_equal 1000, TestClock.now, "#{change} after #{name}"
        assert_equal 1, fake.lines.grep(%r{\AGET /v2/runs/}).size, "#{change} after #{name}"
        # The wait ended without the sandbox, so a new one is not kept.
        deleted = NEW.include?(change) ? ["DELETE /v2/sandboxes/#{id}"] : []
        assert_equal [line, *deleted], changes(fake), "#{change} after #{name}"
      end
    end
  end

  def test_a_refused_change_is_sent_once_and_leaves_nothing_to_delete
    CHANGES.each do |change, (line, before, _, call)|
      client, fake = serve do |r|
        r.method == "GET" ? sandbox(before || "running") : refusal(400, "invalid_request", field: "queue_timeout_seconds")
      end
      api = client.sandboxes
      box = before && api.get("s")
      fake.seen.clear
      assert_fails(code: "invalid_request", field: "queue_timeout_seconds", status: 400) do
        call.call(api, box, queue_timeout_seconds: 0)
      end
      assert_equal [line], fake.lines, change
    end
  end

  def test_a_page_of_a_proxy_is_sent_again_with_the_same_key_and_then_names_its_status
    [500, 520, 530].each do |status|
      client, fake = serve(max_retries: 2) { [status, "<html>error</html>"] }
      error = assert_fails(code: "no_answer", status: status, idempotency_key: "k") do
        client.request("POST", "/v2/sandboxes/s/stop", body: {}, idempotency_key: "k")
      end
      assert_match(/HTTP #{status} came back without an answer/, error.message)
      assert_equal [["POST", "k"]] * 3, fake.seen.map { [_1.method, _1.key] }, status
    end
    # A page of a proxy for a request it refused is not sent again.
    client, fake = serve { [404, "<html>Not found</html>"] }
    assert_fails(code: "no_answer", status: 404) { client.request("GET", "/v2/sandboxes/s") }
    assert_equal 1, fake.seen.size
  end

  def test_a_start_that_waited_too_long_in_the_queue_says_so_and_deletes_nothing
    expired = { code: "queue_expired", message: "There was no room for it in time." }
    CHANGES.each do |change, (line, before, _, call)|
      after = NEW.include?(change) ? "failed" : before
      client, fake = serve(sandbox(before || "running"), sandbox("queued"), sandbox("queued"),
                           sandbox(after, reason: expired))
      api = client.sandboxes
      box = api.get("s")
      error = assert_raises(Heaven::SandboxFailed, change) { call.call(api, box, queue_timeout_seconds: 60) }
      assert_equal [after, "queue_expired"], [error.state, error.handle.reason.code], change
      assert_equal 60, fake.seen[1].json["queue_timeout_seconds"], change
      assert_equal [line], fake.lines.grep_v(/\AGET/), change
    end
  end
end
