# frozen_string_literal: true

require_relative "test_helper"

# box.fs: what it sends, what it returns and what a lost answer means.
class FilesTest < HeavenTest
  FS = "POST /v2/sandboxes/s/fs"
  MIB = 1024 * 1024

  def files(*script, **options, &answer)
    client, fake = answer ? serve(**options) { |r| r.path == "/v2/sandboxes/s" ? sandbox("running") : answer.call(r) } : serve(sandbox("running"), *script, **options)
    [client.sandboxes.get("s").fs, fake]
  end

  def entry(path, kind = "file", size = 1) = { path: path, kind: kind, size: size }

  def test_a_small_file_goes_and_comes_in_one_request
    fs, fake = files([200, "\x00\xFFA".b], [200, { bytes: 3 }], [200, { bytes: 3 }], [200, { bytes: 0 }], [200, { bytes: MIB }])
    read = fs.read("/work/a b")
    assert_equal ["\x00\xFFA".b, Encoding::BINARY], [read, read.encoding]
    assert_equal [3, 3, 0, MIB], [fs.write("/work/a b", "\x00\xFFA".b, idempotency_key: "k"), fs.write("a", "é\n"), fs.write("a", ""),
                                  fs.write("a", "x" * MIB)]
    assert_equal ["GET /v2/sandboxes/s/files?path=%2Fwork%2Fa+b", "POST /v2/sandboxes/s/files?path=%2Fwork%2Fa+b",
                  *["POST /v2/sandboxes/s/files?path=a"] * 3], fake.lines.drop(1)
    assert_equal ["\x00\xFFA".b, "é\n".b, "", "x" * MIB], fake.seen.drop(2).map(&:body)
    assert_equal ["k", 4], [fake.seen[2].key, fake.seen.drop(2).map(&:key).compact.uniq.size]
  end

  # What a write in one request did is not known, so it never goes in another
  # way too.
  def test_a_small_write_that_fails_is_never_sent_as_a_copy
    { :drop => true, refusal(503, "unavailable") => true, refusal(409, "file_refused") => false, refusal(413, "too_large") => false }.each do |answer, doubt|
      fs, fake = files { answer }
      error = assert_raises(Heaven::Error) { fs.write("/work/a", "x", idempotency_key: "k") }
      assert_equal ["k", doubt], [error.idempotency_key, error.outcome_unknown?]
      assert_equal [["POST /v2/sandboxes/s/files?path=%2Fwork%2Fa", "k"]], fake.seen.drop(1).map { [_1.line, _1.key] }.uniq
    end
  end

  def test_a_key_that_a_large_write_cannot_keep_is_refused_before_anything_is_sent
    fs, fake = files
    ["k", ""].each do |key|
      error = assert_fails(code: "invalid_request", field: "idempotency_key", idempotency_key: key, outcome_unknown?: false) do
        fs.write("/work/a", "x" * (MIB + 1), idempotency_key: key)
      end
      assert_match(/takes no idempotency_key, .* has 1048577 bytes.*Nothing was sent\.\z/, error.message)
    end
    assert_equal 1, fake.seen.size
  end

  # +next_cursor+ is the cursor. An older Heaven has only +next+, which a newer
  # one sends too.
  def test_the_pages_of_an_older_and_a_newer_heaven_are_read_to_the_end
    { "older" => [{ next: "a" }, { next: "b" }, {}], "newer" => [{ next: "a", next_cursor: "a" }, { next: "b", next_cursor: "b" }, { next_cursor: nil }],
      "without next" => [{ next_cursor: "a" }, { next_cursor: "b" }, { next_cursor: nil }],
      "changing" => [{ next: "a", next_cursor: nil }, { next_cursor: "b" }, {}] }.each do |name, cursors|
      pages = cursors.each_with_index.map { |cursor, i| [200, { sandbox: "s", entries: i == 1 ? [] : [entry("/work/#{i}")], **cursor }] }
      fs, fake = files(*pages)
      assert_equal %w[/work/0 /work/2], fs.list("/work").map(&:path), name
      assert_equal [nil, "a", "b"], fake.seen.drop(1).map { _1.json["cursor"] }, name
    end
  end

  def test_list_and_search_read_every_page
    { list: [["/work"], { "op" => "list", "path" => "/work" }],
      search: [["/work", "a*b"], { "op" => "search", "path" => "/work", "query" => "a*b" }] }.each do |name, (args, sent)|
      fs, fake = files([200, { sandbox: "s", entries: [entry("/work/a", "directory", 4096), entry("/work/b")], next: "n1" }],
                       [200, { sandbox: "s", entries: [], next: "n2" }],
                       [200, { sandbox: "s", entries: [entry("/work/c", "symlink", 5_000_000_000)] }])
      found = fs.public_send(name, *args)
      assert_equal [["/work/a", "directory", 4096], ["/work/b", "file", 1], ["/work/c", "symlink", 5_000_000_000]],
                   (found.map { [_1.path, _1.kind, _1.size] })
      pages = fake.seen.drop(1)
      assert_equal [sent.merge("limit" => 200), sent.merge("limit" => 200, "cursor" => "n1"),
                    sent.merge("limit" => 200, "cursor" => "n2")], pages.map(&:json)
      assert_empty pages.map(&:key).compact # Nothing is changed.
      assert_equal [FS], pages.map(&:line).uniq
    end
  end

  def test_one_entry_and_whether_it_is_there
    fs, fake = files([200, { sandbox: "s", entry: entry("/work/a b", "file", 3) }], [200, { sandbox: "s", exists: false }],
                     [200, { sandbox: "s", exists: true }], refusal(404, "path_not_found", field: "path"))
    assert_equal Heaven::SandboxEntry.new(path: "/work/a b", kind: "file", size: 3), fs.stat("/work/a b")
    assert_equal [false, true], [fs.exist?("/work/x"), fs.exist?("/work/y")]
    assert_fails(code: "path_not_found", status: 404, field: "path") { fs.stat("/work/x") }
    assert_equal [{ "op" => "stat", "path" => "/work/a b" }, { "op" => "exists", "path" => "/work/x" }], fake.seen[1..2].map(&:json)
  end

  def test_each_change_sends_only_what_was_set_with_its_key
    fs, fake = files { |r| [200, { sandbox: "s", sha256: ("cd" * 32 if r.json["op"] == "edit") }.compact] }
    digest = "a" * 64
    answers = [fs.mkdir("/work/a"), fs.mkdir("/work/a/b", parents: true, idempotency_key: "k"), fs.remove("/work/a"),
               fs.rename("/work/a", "/work/b"), fs.edit("/work/a", "é\n", ""),
               fs.edit("/work/a", "one", "two", expected_sha256: digest)]
    assert_equal [nil, nil, nil, nil, "cd" * 32, "cd" * 32], answers
    sent = fake.seen.drop(1)
    assert_equal [{ "op" => "mkdir", "path" => "/work/a" },
                  { "op" => "mkdir", "path" => "/work/a/b", "parents" => true },
                  { "op" => "remove", "path" => "/work/a" },
                  { "op" => "rename", "path" => "/work/a", "to" => "/work/b" },
                  { "op" => "edit", "path" => "/work/a", "old_text" => "é\n", "new_text" => "" },
                  { "op" => "edit", "path" => "/work/a", "old_text" => "one", "new_text" => "two", "expected_sha256" => digest }],
                 sent.map(&:json)
    assert_equal ["k", 6], [sent[1].key, sent.map(&:key).compact.uniq.size]
  end

  def test_an_edit_never_returns_a_digest_that_would_skip_the_next_check
    [{}, { sha256: nil }, { sha256: "" }, { sha256: 5 }, { sha256: "a" * 63 }, { sha256: "A" * 64 }, { sha256: "#{"a" * 64}\n" },
     { sandbox: nil, sha256: "a" * 64 }].each do |answer|
      fs, fake = files([200, { sandbox: "s", **answer }])
      error = assert_fails(code: "no_answer", idempotency_key: "k", outcome_unknown?: true) { fs.edit("/a", "x", "y", idempotency_key: "k") }
      assert_match(/\AHeaven's answer is not complete\. .* with idempotency key k /, error.message)
      assert_equal 2, fake.seen.size
    end

    # An empty one from elsewhere is sent, so Heaven refuses it.
    fs, fake = files(refusal(400, "invalid_request", field: "expected_sha256"))
    assert_fails(code: "invalid_request", field: "expected_sha256", outcome_unknown?: false) { fs.edit("/a", "x", "y", expected_sha256: "") }
    assert_equal "", fake.seen.last.json["expected_sha256"]
  end

  def test_a_change_whose_answer_was_lost_goes_again_with_its_key
    lost = 2
    fs, fake = files { (lost -= 1) >= 0 ? :drop : [200, { sandbox: "s" }] }
    fs.rename("/work/a", "/work/b")
    assert_equal [1, 1], [fake.seen.drop(1).map(&:key).uniq.size, fake.seen.drop(1).map(&:body).uniq.size]

    fs, = files { :drop }
    error = assert_fails(code: "no_answer", idempotency_key: "k", outcome_unknown?: true) { fs.remove("/work/a", idempotency_key: "k") }
    assert_match(/Send it again with idempotency key k/, error.message)
    # A read changes nothing, so its lost answer leaves nothing in doubt.
    error = assert_fails(code: "no_answer", outcome_unknown?: false) { fs.list("/work") }
    assert_equal "The connection to Heaven failed. Try again in a moment.", error.message
  end

  def test_a_change_that_the_sandbox_did_not_confirm_is_not_sent_again
    fs, fake = files(refusal(409, "outcome_unknown"))
    assert_fails(code: "outcome_unknown", idempotency_key: "k", outcome_unknown?: true) { fs.remove("/work/a", idempotency_key: "k") }
    assert_equal 2, fake.seen.size
  end

  def test_what_cannot_arrive_as_it_is_is_refused_before_anything_is_sent
    fs, fake = files
    [-> { fs.stat("/a\0b") }, -> { fs.stat(nil) }, -> { fs.list("/\xFF") }, -> { fs.rename("/a", "/b\0") }, -> { fs.search("/a", 5) },
     -> { fs.edit("/a", "", "x") }, -> { fs.edit("/a", "\xFF", "x") }, -> { fs.edit("/a", "x", nil) },
     -> { fs.read("/a\0b") }, -> { fs.read(nil) }, -> { fs.write("/a\0", "x") }, -> { fs.write("/a", nil) }, -> { fs.write("/a", 5) },
     -> { fs.copy_from_local(__FILE__, "/a\0") }, -> { fs.copy_to_local("/a\0", "a") }].each do |call|
      error = assert_raises(ArgumentError, &call)
      assert_match(/Nothing was sent\.\z/, error.message)
    end
    assert_equal 1, fake.seen.size
  end
end
