# frozen_string_literal: true

require_relative "test_helper"

# Output that is missing always shows, and output never comes twice.
class StreamTest < HeavenTest
  # What a stream gives for these answers to its reads, from +after+ on.
  def stream(*answers, after: nil)
    client, fake = serve(job("running"), *answers)
    job = client.sandboxes.reconnect(sandbox: "s", job: "j", after: after)
    [job.stream.map { [_1.stdout, _1.truncated, _1.next] }, fake.lines.drop(1).map { _1[/after=([^&]*)/, 1] }]
  end

  def test_missing_output_shows_also_when_the_last_read_has_none
    # Heaven kept only a short copy, and cannot say where in it 3 is.
    parts, = stream(job("finished", truncated: true, next: "9", stdout_bytes: 9), after: "3")
    assert_equal [["", true, "9"]], parts

    # The rest is gone while the command runs on. It shows once.
    parts, asked = stream(job("running", stdout: "abc", next: "3", stdout_bytes: 3), job("running", truncated: true, next: "7", stdout_bytes: 7),
                          job("running", next: "7", stdout_bytes: 7), job("finished", stdout: "z", next: "8", stdout_bytes: 8),
                          job("finished", next: "8", stdout_bytes: 8))
    assert_equal [["abc", false, "3"], ["", true, "7"], ["z", false, "8"]], parts
    assert_equal [nil, "3", "7", "7", "8"], asked

    # No answer says so, but fewer bytes came than the command wrote.
    parts, = stream(job("finished", stdout: "ab", next: "9", stdout_bytes: 5, stderr_bytes: 4), job("finished", next: "9", stdout_bytes: 5, stderr_bytes: 4))
    assert_equal [["ab", false, "9"], ["", true, "9"]], parts
    parts, = stream(job("finished", next: "9", stdout_bytes: 9), after: "3")
    assert_equal [["", true, "9"]], parts
  end

  def test_a_stream_with_all_of_its_output_has_no_empty_or_truncated_part
    parts, = stream(job("running", next: "3", stdout_bytes: 3), job("finished", stdout: "def", next: "6", stdout_bytes: 6), after: "3")
    assert_equal [["def", false, "6"]], parts
    parts, = stream(job("finished", next: "0"))
    assert_empty parts
  end

  def test_a_cursor_that_goes_back_repeats_nothing_and_does_not_spin
    back = job("running", stdout: "abc", next: "3", stdout_bytes: 3)
    parts, asked = stream(back, back, back, job("finished", stdout: "xy", next: "12", stdout_bytes: 12), after: "10")
    assert_equal [["", true, "10"], ["xy", false, "12"]], parts
    assert_equal %w[10 10 10 10], asked
    assert_operator TestClock.now - 1000, :>=, 0.75

    # A command that is over ends the stream at once.
    [job("finished", stdout: "abc", next: "3", stdout_bytes: 3), job("finished", next: "3", stdout_bytes: 3),
     job("finished", stdout: "abc", next: "10", stdout_bytes: 10)].each do |answer|
      parts, asked = stream(answer, after: "10")
      assert_equal [[["", true, "10"]], ["10"]], [parts, asked]
    end

    # So does a read by hand.
    client, = serve(sandbox("running"), back)
    part = client.sandboxes.get("s").logs("j", after: "10")
    assert_equal ["", true, "10"], [part.stdout, part.truncated, part.next]
  end

  def test_an_answer_without_a_cursor_never_starts_the_output_again
    parts, asked = stream(job("running", next: nil), job("running", next: ""), job("finished", stdout: "d", next: "4", stdout_bytes: 4), after: "3")
    assert_equal [[["d", false, "4"]], %w[3 3 3]], [parts, asked]
    assert_fails(code: "no_answer") { stream(job("running", stdout: "abc", next: nil)) }
  end

  def test_no_null_and_an_empty_cursor_are_the_start
    ['{"sandbox":"s","job":"j"}', '{"sandbox":"s","job":"j","after":null}', '{"sandbox":"s","job":"j","after":""}'].each do |saved|
      client, fake = serve(job("running"), job("finished", stdout: "a", next: "1", stdout_bytes: 1),
                           job("finished", stdout: "a", next: "1", stdout_bytes: 1), sandbox("running"),
                           job("finished", stdout: "a", next: "1", stdout_bytes: 1))
      job = client.sandboxes.reconnect(saved)
      assert_equal ["a"], job.stream.map(&:stdout)
      assert_equal ["a"], job.stream(after: "").map(&:stdout)
      assert_equal "a", client.sandboxes.get(job.sandbox_id).logs("j", after: "").stdout
      assert_equal ["GET /v2/sandboxes/s/jobs/j/logs?wait_seconds=20"] * 2 + ["GET /v2/sandboxes/s", "GET /v2/sandboxes/s/jobs/j/logs"],
                   fake.lines.drop(1)
      assert_equal({ "sandbox" => "s", "job" => "j" }, job.reference(after: ""))
    end
  end

  def test_a_character_cut_between_two_programs_arrives_whole_as_raw_bytes
    cut = "caf\xC3".b
    first = job("running", encoding: "base64", stdout: [cut].pack("m0"), next: "4", stdout_bytes: 4)
    last = job("finished", encoding: "base64", stdout: ["\xA9!".b].pack("m0"), next: "6", stdout_bytes: 6)
    client, = serve(sandbox("running"), job("running"), first)
    job = client.sandboxes.get("s").exec("cmd", wait: false)
    part = job.stream.first
    saved = JSON.generate(job.reference(after: part.next))
    client, = serve(job("running"), last)
    rest = client.sandboxes.reconnect(saved).stream.map(&:stdout_raw).join
    assert_equal "café!", (part.stdout_raw + rest).force_encoding("UTF-8")

    # In one program the text is whole too, and an end within a character
    # shows as one that is not text.
    assert_equal [["caf", false, "4"], ["é!", false, "6"]], stream(first, last)[0]
    assert_equal [["caf\u{FFFD}", false, "4"]], stream(job("finished", encoding: "base64", stdout: [cut].pack("m0"), next: "4", stdout_bytes: 4))[0]
    parts, = stream(first, job("finished", next: "4", stdout_bytes: 4))
    assert_equal "caf\u{FFFD}", parts.map(&:first).join
  end
end
