# frozen_string_literal: true

require "timeout"
require_relative "test_helper"

# The open input of a command: every byte arrives once and in order, whatever
# happens to the answers.
class InputTest < HeavenTest
  EXEC = "POST /v2/sandboxes/s/exec"
  INPUT = "POST /v2/sandboxes/s/jobs/j/input"

  # A command that takes its input as a sandbox does. It skips what it has,
  # takes nothing after a gap and can be slow to read or stop reading. Once it
  # is over, Heaven only repeats the offset that it was asked.
  class Command
    attr_accessor :got, :take, :ended, :closed, :over, :starting
    attr_reader :parts

    def initialize(got = "")
      @got = got.b
      @take = nil # the most bytes for each request
      @parts = []
      @lock = Mutex.new
    end

    def answer(request)
      @lock.synchronize do
        part = request.json
        raise "input with a key" if request.key
        raise "wrong fields #{part.keys}" unless part.keys.sort == %w[data end offset]

        data = part["data"].unpack1("m0")
        raise "a part of #{data.bytesize} bytes" if data.bytesize > 512 * 1024

        @parts << part
        next reply(part["offset"]) if over
        next reply(0) if starting

        skip = @got.bytesize - part["offset"]
        if !closed && !ended && skip >= 0
          rest = data.byteslice(skip, data.bytesize) || "".b
          taken = rest.byteslice(0, take || rest.bytesize)
          @got << taken
          self.ended = part["end"] && taken.bytesize == rest.bytesize
        end
        reply(@got.bytesize)
      end
    end

    def reply(offset) = [200, { sandbox: "s", job: "j", offset: offset, closed: !!(closed || ended || over) }]
  end

  # A sandbox with one command. The block can answer an input request first,
  # with :lose to lose its answer after the command took the part.
  def running(command = Command.new, **options)
    client, fake = serve(**options) do |r|
      if r.path == "/v2/sandboxes/s" then sandbox("running")
      elsif r.line == INPUT
        special = yield(r) if block_given?
        next special if special && special != :lose

        answer = command.answer(r)
        special ? :drop : answer
      elsif command.ended || command.closed || command.over
        job("finished", stdout: [command.got].pack("m0"), encoding: "base64", stdout_bytes: command.got.bytesize)
      else job("running")
      end
    end
    [client.sandboxes.get("s"), fake, command]
  end

  def open(box, **options) = box.exec("cat", stdin_open: true, wait: false, **options)

  def inputs(fake) = fake.seen.select { _1.line == INPUT }

  def test_input_goes_in_parts_and_ends_with_the_command_run_once
    box, fake, command = running
    job = open(box, stdin_timeout_seconds: 120)
    assert_equal 6, job.write_stdin("héé ") # A new command has none, so nobody asks.
    assert_equal 10, job.write_stdin("two ")
    assert_equal 12, job.write_stdin("\xFF\x00".b)
    assert_equal 12, job.write_stdin("") # only says that the input goes on
    assert_nil job.close_stdin
    assert_nil job.close_stdin
    assert_equal "héé two \xFF\x00".b, job.wait.stdout_raw
    assert_equal [{ "command" => "cat", "stdin_open" => true, "stdin_timeout_seconds" => 120 }],
                 (fake.seen.select { _1.line == EXEC }.map(&:json))
    assert_equal [[0, "héé ".b, false], [6, "two ", false], [10, "\xFF\x00".b, false], [12, "", false], [12, "", true]],
                 (command.parts.map { [_1["offset"], _1["data"].unpack1("m0"), _1["end"]] })
  end

  def test_a_large_write_goes_in_parts_as_fast_as_the_command_reads
    data = Random.new(1).bytes((1024 * 1024) + 77)
    box, _, command = running
    command.take = 300_000
    job = open(box)
    assert_equal data.bytesize, job.write_stdin(data)
    job.close_stdin
    assert_equal data, command.got
    assert_equal [0, 300_000, 600_000, 900_000, 1_048_653], command.parts.map { _1["offset"] }
  end

  def test_a_part_whose_answer_was_lost_goes_again_byte_for_byte_and_arrives_once
    lost = 5
    box, fake, command = running { :lose if (lost -= 1) >= 0 }
    job = open(box)
    assert_equal 3, job.write_stdin("abc")
    assert_equal "abc", command.got
    assert_equal 1, inputs(fake).map(&:body).uniq.size
    assert_equal 1, fake.lines.count(EXEC)
  end

  def test_a_write_in_doubt_is_finished_only_with_the_same_bytes
    down = true
    box, fake, command = running { :lose if down }
    job = open(box)
    began = TestClock.now
    error = assert_fails(code: "no_answer", job: "j", idempotency_key: nil, outcome_unknown?: true) { job.write_stdin("abc") }
    assert_operator TestClock.now - began, :>=, 300
    assert_match(/Make the same call again to go on\. No byte arrives twice\.\z/, error.message)
    sent = fake.seen.size
    refused = lambda do
      [-> { job.write_stdin("def") }, -> { job.write_stdin("ab") }, -> { job.write_stdin("", at: 0) }, -> { job.close_stdin },
       -> { job.close_stdin(at: 3) }].each do |call|
        assert_fails(code: "stdin_conflict", job: "j", outcome_unknown?: true, &call)
      end
    end
    refused.call
    assert_equal sent, fake.seen.size

    # Saying that the input goes on, or asking how far it is, settles nothing.
    down = false
    assert_equal 3, job.write_stdin("")
    assert_equal Heaven::SandboxStdin.new(offset: 3, closed: false), job.stdin_status
    refused.call
    assert_equal 3, job.write_stdin("abc")
    assert_equal 6, job.write_stdin("def")
    job.close_stdin
    assert_equal "abcdef", command.got
    assert_equal 1, fake.lines.count(EXEC)
  end

  def test_a_command_that_does_not_read_holds_the_write_and_a_timeout_ends_only_the_wait
    box, fake, command = running
    command.take = 0
    job = open(box)
    began = TestClock.now
    error = assert_fails(Heaven::SandboxTimeout, code: "timeout", handle: job) { job.write_stdin("abcdef", timeout: 5) }
    assert_match(/did not take the input in time/, error.message)
    assert_in_delta 5, TestClock.now - began
    inputs(fake).each_cons(2) { |a, b| assert_operator b.at - a.at, :>=, 0.25, "asked too fast" }
    assert_empty fake.lines.grep(/cancel/)

    command.take = 4
    assert_equal 6, job.write_stdin("abcdef", timeout: 5)
    assert_equal "abcdef", command.got
  end

  def test_a_write_waits_until_the_command_takes_input
    command = Command.new
    command.starting = true
    asked = 0
    box, = running(command) do
      command.starting = false if (asked += 1) == 4
      nil
    end
    job = open(box)
    assert_equal 4, job.write_stdin("then")
    assert_equal "then", command.got
  end

  def test_a_write_to_a_command_that_takes_no_more_is_an_error_whatever_offset_comes_back
    # The command runs on without its input, and Heaven says what it had. Or
    # it is over, and Heaven repeats the offset it was asked.
    %i[closed= over=].each do |how|
      [0, 2].each do |more|
        box, fake, command = running
        job = open(box)
        assert_equal 4, job.write_stdin("abcd")
        command.got << ("x" * more)
        command.public_send(how, true)
        error = assert_fails(code: "stdin_closed", job: "j", outcome_unknown?: false) { job.write_stdin("ef") }
        assert_match(/How much of the last 2 bytes arrived is not known\./, error.message)
        sent = fake.seen.size
        # Nothing more is sent, and the missing bytes stay an error.
        [-> { job.write_stdin("ef") }, -> { job.write_stdin("") }, -> { job.close_stdin }].each do |call|
          assert_fails(code: "stdin_closed", &call)
        end
        assert_equal Heaven::SandboxStdin.new(offset: nil, closed: true), job.stdin_status
        assert_equal sent, fake.seen.size
      end
    end
  end

  def test_ending_the_input_of_a_command_that_is_over_is_no_error_if_every_byte_arrived
    box, _, command = running
    job = open(box)
    job.write_stdin("abcd")
    command.over = true
    assert_nil job.close_stdin
    assert_equal "abcd", job.wait.stdout
  end

  def test_the_end_goes_again_ever_more_slowly_until_the_input_is_closed
    still = 7
    slow = lambda do |r|
      [200, { sandbox: "s", job: "j", offset: 3, closed: false }] if r.json["end"] && (still -= 1) >= 0
    end
    box, fake, = running(&slow)
    job = open(box)
    job.write_stdin("abc")
    assert_nil job.close_stdin
    ends = inputs(fake).drop(1)
    assert_equal [8, [{ "offset" => 3, "data" => "", "end" => true }]], [ends.size, ends.map(&:json).uniq]
    assert_equal [0.25, 0.5, 1, 2, 4, 5, 5], (ends.each_cons(2).map { |a, b| (b.at - a.at).round(3) })

    still = 1000
    box, = running(&slow)
    job = open(box)
    job.write_stdin("abc")
    began = TestClock.now
    assert_fails(Heaven::SandboxTimeout, handle: job) { job.close_stdin(timeout: 12) }
    assert_in_delta 12, TestClock.now - began
  end

  def test_threads_that_share_a_job_write_one_after_another
    box, _, command = running
    command.take = 7
    job = open(box)
    texts = 8.times.map { |i| i.to_s * 50 }
    # Every handle from the same exec is the same input.
    texts.map { |text| Thread.new { job.dup.write_stdin(text) } }.each(&:join)
    job.close_stdin
    assert_equal texts, command.got.scan(/(?:.{50})/).sort
  end

  def test_a_writer_that_waits_for_another_keeps_its_own_timeout
    arrived = Queue.new
    release = Queue.new
    box, _, command = running { |r| (arrived << true) && release.pop && nil if r.json["offset"].zero? }
    job = open(box)
    first = Thread.new { job.write_stdin("one ") }
    arrived.pop
    assert_raises(Heaven::SandboxTimeout) { job.write_stdin("two", timeout: 0) }
    release << true
    first.join
    assert_equal 7, job.write_stdin("two")
    assert_equal "one two", command.got
  end

  def test_a_write_that_the_caller_stops_goes_on_with_the_same_bytes
    arrived = Queue.new
    release = Queue.new
    held = true
    box, _, command = running do
      if held
        arrived << true
        release.pop
        held = false
        :lose
      end
    end
    job = open(box)
    thread = Thread.new { job.write_stdin("abc") }
    thread.report_on_exception = false
    arrived.pop
    thread.raise(Timeout::Error, "stopped")
    assert_raises(Timeout::Error) { thread.join }
    release << true
    assert_fails(code: "stdin_conflict") { job.close_stdin }
    assert_equal 3, job.write_stdin("abc")
    assert_equal "abc", command.got
  end

  # Every way to a command that can have input already: by its ID, from a
  # reference, and with a key that was used before.
  def found(box)
    api = box.instance_variable_get(:@api)
    { "its ID" => box.result("j"), "a reference" => api.reconnect(sandbox: "s", job: "j"), "its key" => open(box, idempotency_key: "j") }
  end

  def test_a_command_that_has_input_takes_more_only_from_a_place_that_the_caller_names
    ["its ID", "a reference", "its key"].each do |how|
      box, _, command = running(Command.new("before "))
      job = found(box).fetch(how)
      command.parts.clear
      error = assert_fails(code: "stdin_offset", job: "j", outcome_unknown?: false) { job.write_stdin("after") }
      assert_match(/already has 7 bytes of input.*at: 0 .*at: 7 .*Nothing was sent\./, error.message)
      assert_fails(code: "stdin_offset") { job.close_stdin }
      assert_fails(code: "stdin_offset") { job.write_stdin("after", at: 8) }
      assert_equal ["before ", [""]], [command.got, command.parts.map { _1["data"] }.uniq], how

      at = job.stdin_status.offset
      assert_equal 12, job.write_stdin("after", at: at)
      assert_equal 13, job.write_stdin("!")
      job.close_stdin
      assert_equal "before after!", command.got, how
    end
  end

  def test_the_same_input_can_go_again_from_its_start_and_nothing_arrives_twice
    box, _, command = running
    first = open(box, idempotency_key: "j")
    assert_equal 4, first.write_stdin("one ") # Heaven says that it has none yet.
    first.write_stdin("two ")

    job = open(box, idempotency_key: "j")
    assert_equal 4, job.write_stdin("one ", at: 0)
    # It would lose what it has not seen again.
    error = assert_fails(code: "stdin_offset") { job.close_stdin }
    assert_match(/you sent only the first 4 of them again/, error.message)
    assert_equal 8, job.write_stdin("two ")
    assert_equal 14, job.write_stdin("three ")
    job.close_stdin
    assert_equal "one two three ", command.got

    # An empty write can say where the next one begins.
    job = box.result("j")
    command.ended = false
    assert_equal 0, job.write_stdin("", at: 0)
    assert_equal [4, 8, 14, 15], ["one ", "two ", "three ", "."].map { job.write_stdin(_1) }
    assert_equal "one two three .", command.got

    # The input can also end where the first program left it.
    box, _, command = running(Command.new("all"))
    assert_fails(code: "stdin_offset") { box.result("j").close_stdin(at: 2) }
    assert_nil box.result("j").close_stdin(at: 3)
    assert_equal ["all", true], [command.got, command.ended]
  end

  def test_a_command_that_is_over_says_nothing_about_input_it_had
    box, _, command = running(Command.new("one "))
    command.over = true
    found(box).each do |how, job|
      assert_equal Heaven::SandboxStdin.new(offset: nil, closed: true), job.stdin_status, how
    end
    found(box).each_value { |job| assert_fails(code: "stdin_closed") { job.write_stdin("one ", at: 0) } }
    found(box).each_value { |job| assert_nil job.close_stdin }
  end

  def test_a_write_in_doubt_can_be_settled_by_naming_where_other_bytes_begin
    down = true
    box, _, command = running { :lose if down }
    job = open(box)
    assert_fails(code: "no_answer") { job.write_stdin("abc", timeout: 900) }
    down = false
    assert_equal 6, job.write_stdin("def", at: job.stdin_status.offset)
    job.close_stdin
    assert_equal "abcdef", command.got
  end

  def test_input_of_another_writer_is_never_taken_for_the_bytes_that_were_sent
    box, _, command = running
    job = open(box)
    job.write_stdin("abc")
    command.got << "other"
    assert_fails(code: "stdin_conflict", job: "j", outcome_unknown?: false) { job.write_stdin("def") }
    assert_fails(code: "stdin_conflict") { job.close_stdin }
  end

  def test_a_sandbox_or_site_without_open_input_refuses_once_and_nothing_runs_instead
    { "sandbox_outdated" => refusal(409, "sandbox_outdated"),
      "invalid_request" => refusal(400, "invalid_request", field: "stdin_open") }.each do |code, reply|
      client, fake = serve(sandbox("running"), reply)
      box = client.sandboxes.get("s")
      error = assert_fails(code: code, outcome_unknown?: false, idempotency_key: "mine") { open(box, idempotency_key: "mine") }
      assert_equal "stdin_open", error.field if code == "invalid_request"
      assert_equal ["GET /v2/sandboxes/s", EXEC], fake.lines
    end
  end

  def test_a_command_cancelled_at_its_input_deadline_shows_in_its_state_and_not_in_its_exit_code
    [143, 0].each do |exit_code|
      client, = serve(sandbox("running"), job("running"), job("cancelled", exit_code: exit_code))
      done = open(client.sandboxes.get("s"), stdin_timeout_seconds: 5).wait
      assert_equal ["cancelled", exit_code], [done.state, done.exit_code]
    end
  end

  def test_a_refusal_keeps_its_details_and_a_busy_sandbox_gets_the_part_again
    busy = 2
    box, fake, command = running { refusal(409, "sandbox_busy", retry_after_seconds: 1) if (busy -= 1) >= 0 }
    assert_equal 3, open(box).write_stdin("abc")
    assert_equal ["abc", 3, 1], [command.got, inputs(fake).size, inputs(fake).map(&:body).uniq.size]

    box, = running { refusal(409, "wrong_state", state: "paused") }
    assert_fails(code: "wrong_state", state: "paused", job: "j", outcome_unknown?: false) { open(box).write_stdin("abc") }

    # An answer that says nothing leaves the bytes in doubt.
    box, = running { [200, { offset: -1, closed: false }] }
    assert_fails(code: "no_answer", job: "j", outcome_unknown?: true) { open(box).write_stdin("abc") }
  end

  def test_wrong_calls_are_refused_before_anything_is_sent
    box, fake, = running
    assert_raises(ArgumentError) { box.exec("cat", stdin_open: true) }
    assert_raises(ArgumentError) { box.exec("cat", stdin_open: true, on_stdout: ->(_) {}) }
    assert_raises(ArgumentError) { box.exec("cat", stdin_timeout_seconds: 5, wait: false) }
    # Input comes with the command or while it runs, never both.
    ["first", ""].each { |given| assert_raises(ArgumentError) { open(box, stdin: given) } }
    assert_equal 1, fake.seen.size
    job = open(box)
    [nil, 5, $stdin].each { |bad| assert_raises(ArgumentError) { job.write_stdin(bad) } }
    [-1, "0", 1.5].each { |bad| assert_raises(ArgumentError) { job.write_stdin("a", at: bad) } }
    assert_equal 2, fake.seen.size
  end
end
