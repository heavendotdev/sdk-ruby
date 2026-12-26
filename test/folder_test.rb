# frozen_string_literal: true

require "digest"
require "tmpdir"
require "timeout"
require "zlib"
require_relative "test_helper"

# What a copy writes on this computer, whatever the sandbox sends.
class FolderTest < HeavenTest
  CHUNK = 512 * 1024
  AT_ONCE = 4
  FOLDER = "5"
  FILE = "0"
  LINK = "2"
  TOP = [FOLDER, ".", ""].freeze

  def setup
    super
    skip "it needs links and permissions" if File::ALT_SEPARATOR
    @scratch = []
    @lost = {}.compare_by_identity
  end

  def teardown
    super
    @scratch&.each do |dir|
      FileUtils.chmod_R("u+rwx", dir)
      FileUtils.rm_rf(dir)
    end
  end

  def scratch
    dir = Dir.mktmpdir("heaven-folder-")
    @scratch << dir
    File.realpath(dir)
  end

  # A stream as a sandbox could make it, honest or not. Each item is a type
  # flag, a name, the content or link target, and PAX records.
  def stream(items, damaged: false)
    tar = "".b
    items.each_with_index do |(kind, name, content, pax), i|
      unless pax.nil? || pax.empty?
        records = pax.map { |key, value| record(key, value) }.join.b
        tar << header("pax", "x", records.bytesize, "") << padded(records)
      end
      file = kind == FILE
      block = header(name, kind, file ? content.bytesize : 0, file ? "" : content)
      block[100] = "9" if damaged && i == 1
      tar << block
      tar << padded(content) if file
    end
    Zlib.gzip(tar + ("\0" * 1024))
  end

  def record(key, value)
    body = " #{key}=#{value}\n".b
    length = body.bytesize
    length += 1 until length.to_s.size + body.bytesize == length
    "#{length}#{body}".b
  end

  def padded(data) = data.b + ("\0" * ((-data.bytesize) % 512))

  def header(name, kind, size, link)
    fields = [name, format("%07o", kind == FOLDER ? 0o755 : 0o644), "0000000", "0000000", format("%011o", size),
              format("%011o", 1), " " * 8, kind, link, "ustar", "00", "", "", "", "", ""]
    block = fields.map(&:b).pack("a100a8a8a8a12a12a8aa100a6a2a32a32a8a8a155x12")
    block[148, 8] = format("%06o\0 ", block.bytes.sum)
    block
  end

  # Everything below a folder: links by where they lead, files by mode and
  # content.
  def tree(folder)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: folder).reject { File.basename(_1) == "." }.sort.to_h do |name|
      path = File.join(folder, name)
      found = File.lstat(path)
      value = if found.symlink? then File.readlink(path)
              elsif found.file? then [format("%o", found.mode & 0o7777), File.binread(path)]
              else [format("%o", found.mode & 0o7777), "/"]
              end
      [name, value]
    end
  end

  # A sandbox that holds one stream. Every second answer is lost, after the
  # sandbox acted on it. The block can answer a request first. +changed+ has the
  # files that a program wrote to meanwhile.
  def holding(content, files, changed: nil)
    received = {}
    calls = 0
    lock = Mutex.new
    client, fake = serve(max_retries: 9) do |r|
      special = yield r if block_given?
      next special if special
      next sandbox("running") if r.method == "GET"

      step = r.json["transfer"]
      upload = step["direction"] == "unpack"
      offset = step.fetch("offset", 0)
      lost = lock.synchronize do
        received[offset] = r.json["data"].unpack1("m0") if upload && step["step"] == "chunk"
        content = received.sort.map(&:last).join.b if upload && step["step"] == "commit"
        @lost[r] = true if (calls += 1).odd?
      end
      next :drop if lost
      next refusal(409, "file_refused") if step["step"] == "commit" && step["digest"] != Digest::SHA256.hexdigest(content)

      data = !upload && step["step"] == "chunk" ? content.byteslice(offset, CHUNK) || "".b : "".b
      ends = offset + data.bytesize
      [200, { run: "r", size: content.bytesize, offset: ends, data: [data].pack("m0"),
              growing: step["step"] == "chunk" && ends < content.bytesize, files: files, changed: changed }.compact]
    end
    @fake = fake
    client.sandboxes.get("s")
  end

  def test_a_folder_comes_back_as_it_was_also_when_answers_are_lost
    top = scratch
    source = File.join(top, "source")
    target = File.join(top, "target")
    long = "n" * 120
    FileUtils.mkdir_p(File.join(source, long))
    File.write(File.join(source, long, "é"), "deep")
    File.chmod(0o755, File.join(source, long, "é"))
    File.write(File.join(source, "zero"), "")
    File.utime(Time.at(-5.5), Time.at(-5.5), File.join(source, "zero"))
    File.binwrite(File.join(source, "big"), (0...60_000).map { Digest::SHA256.digest(_1.to_s) }.join)
    File.symlink("/etc/passwd", File.join(source, "link"))
    Dir.mkdir(File.join(source, "empty"), 0o500)
    box = holding("".b, 4)
    assert_equal Heaven::SandboxCopy.new(4, [], []), box.upload(source, "app")
    assert_operator @fake.seen.count { _1.json&.dig("transfer", "step") == "chunk" }, :>=, 4
    Dir.mkdir(target)
    File.write(File.join(target, "mine"), "stays")
    assert_equal Heaven::SandboxCopy.new(4, [], []), box.download("app", target)
    assert_equal(-5.5, File.stat(File.join(target, "zero")).mtime.to_r)
    assert_equal "stays", File.read(File.join(target, "mine"))
    File.unlink(File.join(target, "mine"))
    assert_equal tree(source), tree(target)
    assert_equal %w[source target], Dir.children(top).sort
  end

  # The cases of contract.json that all SDKs share. The disk under the test
  # says which result is right.
  def test_names_that_meet_on_this_disk_leave_the_first_and_name_the_others
    cases = JSON.parse(File.read(File.expand_path("contract.json", __dir__), encoding: "UTF-8")).fetch("folders")
    refute_empty cases
    cases.each do |c|
      probe = scratch
      target = scratch
      File.write(File.join(probe, c["alike"][0]), "")
      there = File.symlink?(File.join(probe, c["alike"][1])) || File.exist?(File.join(probe, c["alike"][1]))
      want = c[there ? "together" : "apart"]
      c["here"].each { |name, content| File.write(File.join(target, name), content) }
      items = [TOP] + c["sent"].map do |name, content|
        if content == "/" then [FOLDER, name, ""]
        elsif content.start_with?("-> ") then [LINK, name, content.delete_prefix("-> ")]
        else [FILE, name, content]
        end
      end
      items.each { |item| item << { "path" => item[1] } unless item == TOP }
      copied = holding(stream(items), items.count { _1.first != FOLDER }).download("app", target)
      assert_equal Heaven::SandboxCopy.new(want["files"], want["skipped"], []), copied, c["name"]
      want["holds"].each do |name, content|
        path = File.join(target, name)
        found = if File.symlink?(path) then "-> #{File.readlink(path)}"
                elsif File.directory?(path) then "/"
                else File.read(path)
                end
        assert_equal content, found, "#{c["name"]}: #{name}"
      end
      assert_equal want["holds"].size, tree(target).size, c["name"]
    end
  end

  # What a sandbox answers about its files before a large copy: +there+ has
  # the kind of each path, and perhaps the path that the system knows it by. A
  # read in one request is refused, as for any file of more than 1 MiB.
  def looking(there = { "/work/a" => "file" })
    lambda do |r|
      next refusal(409, "file_refused") if r.path.end_with?("/files")
      next unless r.path.end_with?("/fs")

      path = r.json["path"]
      kind, real = there.fetch(path) { ["directory", path.chomp("/")] if path.end_with?("/") }
      next refusal(404, "path_not_found") if kind.nil?

      [200, { sandbox: "s", entry: { path: real || path, kind: kind, size: 0 } }]
    end
  end

  def steps = @fake.seen.filter_map { _1.json&.dig("transfer") if _1.path.end_with?("/transfer") }

  # How the sandbox saw a copy that failed: one start and one abort, and a commit
  # only if the whole stream had come. A step whose answer was lost is sent again,
  # so it counts when it was answered. The abort does not wait for the chunks that
  # are on their way, because the sandbox may be holding them and the abort is
  # what lets them go. So those can arrive after it, each of them once, and
  # nothing else can.
  def assert_aborted(what = nil, commit: false)
    seen = @fake.seen.select { _1.path.end_with?("/transfer") }
    names = ->(requests) { requests.map { _1.json["transfer"]["step"] } }
    expected = ["start", *("commit" if commit), "abort"]
    assert_equal expected, names[seen.reject { @lost.key?(_1) }] - ["chunk"], what
    assert_equal expected, (names[seen] - ["chunk"]).uniq, what
    assert_equal 1, seen.map { _1.json["transfer"]["id"] }.uniq.size, what
    late = seen.drop(names[seen].index("abort")).filter_map { _1.json["transfer"]["offset"] }
    assert_operator late.size, :<=, commit ? 0 : AT_ONCE, what
    assert_equal late.uniq, late, what
  end

  LARGE = (1024 * 1024) + 1

  def test_a_large_file_is_written_and_read_whole_also_when_answers_are_lost
    bytes = Random.new(2).bytes(3 * LARGE)
    { "/srv/a/big" => { "/srv/a/big" => "file" }, "/srv/a/new" => {} }.each do |path, there|
      box = holding("".b, 1, &looking(there))
      assert_equal bytes.bytesize, box.fs.write(path, bytes)
      assert_equal [path, "unpack"], steps.first.values_at("path", "direction")
      assert_equal 1, steps.map { _1["id"] }.uniq.size
      assert_empty @fake.lines.grep(%r{/files}), "it was sent in one request too"
      assert_empty @fake.seen.map(&:key).compact

      there[path] = "file"
      # Only root can read it, as after a small write.
      back = File.join(scratch, "back")
      box.fs.copy_to_local(path, back)
      assert_equal ["600", bytes], tree(File.dirname(back))["back"]

      read = box.fs.read(path)
      assert_equal [bytes, Encoding::BINARY], [read, read.encoding]
    end
    assert_equal "", holding(stream([[FILE, ".", ""]]), 1, &looking).fs.read("/work/a")
  end

  def test_nothing_is_left_on_this_computer_by_a_large_read_or_write
    tmp = scratch
    before = ENV.fetch("TMPDIR", nil)
    ENV["TMPDIR"] = tmp
    Dir.chdir(tmp) do
      box = holding("".b, 1, &looking)
      box.fs.write("/work/a", "x" * LARGE)
      box.fs.read("/work/a")
      assert_raises(Heaven::Error) { holding(stream([TOP]), 0, &looking).fs.read("/work/a") }
    end
    assert_empty Dir.children(tmp)
  ensure
    ENV["TMPDIR"] = before
  end

  # A copy would follow the link, and make a file of a path that names a folder.
  def test_a_large_write_replaces_only_a_file_and_looks_before_it_sends_anything
    { "/work/link" => [{ "/work/link" => "symlink" }, "file_refused", /is a link, .* Nothing was sent\.\z/],
      "/work/app" => [{ "/work/app" => "directory" }, "file_refused", /is a folder, /],
      "/dev/sda" => [{ "/dev/sda" => "other" }, "file_refused", /is no regular file, /],
      "/work/new/" => [{}, "file_refused", /names a folder/], "/work/new/." => [{}, "file_refused", /names a folder/],
      "/work/app/.." => [{}, "file_refused", /names a folder/], ".." => [{}, "file_refused", /names a folder/],
      "/" => [{}, "file_refused", /names a folder/] }.each do |path, (there, code, message)|
      box = holding("".b, 1, &looking(there))
      error = assert_fails(code: code, outcome_unknown?: false) { box.fs.write(path, "x" * LARGE) }
      assert_match(message, error.message)
      assert_empty steps, path
    end

    # Without its folder, or in a sandbox that cannot look.
    { "path_not_found" => %w[/work/none/big /work/none/], "not_a_directory" => %w[/work/none/big], "sandbox_outdated" => %w[/work/none/big] }.each do |code, looks|
      box = holding("".b, 1) { |r| refusal(409, code) if r.path.end_with?("/fs") }
      assert_fails(code: code, outcome_unknown?: false) { box.fs.write("/work/none/big", "x" * LARGE) }
      assert_equal looks.map { ["stat", _1] }, @fake.seen.drop(1).map { _1.json.values_at("op", "path") }
    end
  end

  # A copy goes by the text of a path, so it gets the path that the system
  # finds for the file, or for the folder of a new one.
  def test_a_large_file_goes_where_its_path_leads_and_not_where_its_text_does
    there = { "/work/link/../big" => ["file", "/srv/big"], "/work/link/../" => ["directory", "/srv"], "big" => ["file", "/work/big"],
              "." => ["directory", "/work"], "/" => ["directory", "/"] }
    { "/work/link/../big" => "/srv/big", "/work/link/../new" => "/srv/new", "big" => "/work/big", "new" => "/work/new", "/new" => "/new" }.each do |path, real|
      box = holding("".b, 1, &looking(there))
      box.fs.write(path, "x" * LARGE)
      assert_equal [real], steps.map { _1["path"] }.uniq
      next unless there.key?(path)

      @fake.seen.clear
      assert_equal LARGE, box.fs.read(path).bytesize
      assert_equal [real], steps.map { _1["path"] }.uniq
    end
  end

  LOOK = /The copy may be in place, so look at the path before you send it again\.\z/

  # +growing+ to a commit says that the sandbox still checks the copy or puts it
  # in place. Then even a plain refusal does not say what it did.
  def test_no_later_answer_settles_a_copy_that_the_sandbox_began_to_put_in_place
    file = File.join(scratch, "big")
    File.binwrite(file, "x" * LARGE)
    growing = [200, { run: "r", size: 0, offset: 0, growing: true }]
    { "fs.write" => ->(box) { box.fs.write("/work/a", "x" * LARGE) },
      "fs.copy_from_local" => ->(box) { box.fs.copy_from_local(file, "/work/a") },
      "upload" => ->(box) { box.upload(file, "/work/a") } }.each do |name, call|
      { "wrong_state" => refusal(409, "wrong_state", state: "paused"), "file_refused" => refusal(409, "file_refused"), "forbidden" => refusal(403, "forbidden"),
        "no_answer" => :drop }.each do |code, last|
        [[last], [growing, last], [growing, growing, last]].each do |answers|
          doubt = answers.size > 1 || last == :drop
          commits = 0
          box = holding("".b, 1) { |r| looking.call(r) || (answers[(commits += 1) - 1] || last if r.json&.dig("transfer", "step") == "commit") }
          error = assert_fails(code: code, outcome_unknown?: doubt, idempotency_key: nil) { call.call(box) }
          what = "#{name}, #{code} as answer #{answers.size}"
          assert_equal doubt, error.message.match?(LOOK), "#{what}: #{error.message}"
          assert_equal [("paused" if code == "wrong_state")], [error.state], what
          # It was one copy, which is over, and the file never went in another way.
          assert_equal [1, "abort"], [steps.map { _1["id"] }.uniq.size, steps.last["step"]], what
          assert_empty @fake.lines.grep(%r{/files}), what
        end
      end
    end
  end

  # A file in /proc says that it is empty, so a copy has one byte of it. One that
  # shrinks can be cut off as well.
  def test_a_file_that_a_copy_may_have_cut_off_is_the_refusal_of_the_first_read
    ["c", "x" * (LARGE - 1)].each do |part|
      box = holding(stream([[FILE, ".", part]]), 1, changed: ["."], &looking)
      error = assert_fails(code: "file_refused", status: 409, outcome_unknown?: false) { box.fs.read("/work/a") }
      assert_equal "Refused with file_refused.", error.message
      assert_equal "commit", steps.last["step"] # The copy itself worked.
    end
    # What only a copy can carry is there, as is a file that is shorter by now.
    assert_equal LARGE, holding(stream([[FILE, ".", "x" * LARGE]]), 1, changed: ["."], &looking).fs.read("/work/a").bytesize
    assert_equal "short", holding(stream([[FILE, ".", "short"]]), 1, &looking).fs.read("/work/a")
  end

  def test_what_is_no_file_is_not_copied_to_read_it
    { "path_not_found" => ["/work/none", /./], "file_refused" => ["/work/app", %r{\A/work/app is a folder\.\z}] }.each do |code, (path, message)|
      box = holding("".b, 1, &looking({ "/work/app" => "directory" }))
      assert_match(message, assert_fails(code: code, outcome_unknown?: false) { box.fs.read(path) }.message)
      assert_equal ["GET /v2/sandboxes/s/files?#{URI.encode_www_form(path: path)}", "POST /v2/sandboxes/s/fs"], @fake.lines.drop(1)
    end
    # Any other refusal is final.
    box = holding("".b, 1) { |r| refusal(403, "permission_missing") if r.path.end_with?("/files") }
    assert_fails(code: "permission_missing") { box.fs.read("/work/a") }
    assert_equal 2, @fake.seen.size
  end

  def test_a_large_write_says_whether_the_file_can_have_changed
    down = lambda do |at|
      box = holding("".b, 1) { |r| looking.call(r) || (:drop if r.json&.dig("transfer", "step") == at) }
      assert_fails(code: "no_answer", idempotency_key: nil, outcome_unknown?: at == "commit") { box.fs.write("/work/a", "x" * LARGE) }
    end
    %w[start chunk].each { |at| refute_match(/may be in place|idempotency key/, down[at].message, at) }
    assert_match(LOOK, down["commit"].message)
    # It is asked for again as the same copy, and never written in another way.
    assert_equal 1, steps.map { _1["id"] }.uniq.size
    assert_empty @fake.lines.grep(%r{/files})
  end

  # Only the copy follows the link and finds out.
  def test_a_link_to_a_folder_is_not_read_as_a_file_and_the_copy_of_it_ends_at_once
    # It would never end: every chunk says that more follows.
    head = stream([TOP, [FILE, "a", Random.new(3).bytes(LARGE)]]).byteslice(0, CHUNK)
    box = holding("".b, 1) do |r|
      looking("/work/link" => "symlink").call(r) || (r.json&.dig("transfer", "step") == "chunk" && [200, { run: "r", size: 1, offset: 1, data: [head].pack("m0"), growing: true }])
    end
    error = assert_fails(code: "file_refused", outcome_unknown?: false) { box.fs.read("/work/link") }
    assert_equal "/work/link leads to a folder and not to a file.", error.message
    assert_operator steps.count { _1["step"] == "chunk" }, :<=, AT_ONCE
    assert_aborted
  end

  def test_a_large_read_is_whole_or_an_error
    file = [FILE, ".", "x" * 5000]
    whole = stream([file])
    { "cut short" => whole.byteslice(0, whole.bytesize / 2), "no gzip" => "plain text".b, "two files" => stream([file, [FILE, "b", "y"]]),
      "a link" => stream([[LINK, ".", "/etc/passwd"]]), "nothing" => stream([]), "wrong at its end" => "#{whole.byteslice(0..-9)}#{"\0" * 8}".b,
      "a damaged header" => stream([[FILE, ".", "x"], file], damaged: true) }.each do |what, content|
      files = what == "nothing" ? 0 : 1
      error = assert_raises(Heaven::Error, what) { holding(content, files, &looking).fs.read("/work/a") }
      assert_equal ["file_refused", false], [error.code, error.outcome_unknown?], "#{what}: #{error.message}"
      assert_aborted(what, commit: what == "nothing")
    end
  end

  def test_fs_copies_as_upload_and_download_do
    top = scratch
    Dir.mkdir(File.join(top, "app"))
    File.write(File.join(top, "app", "a"), "x")
    box = holding("".b, 1)
    assert_equal Heaven::SandboxCopy.new(1, [], []), box.fs.copy_from_local(File.join(top, "app"), "/srv/app")
    assert_equal Heaven::SandboxCopy.new(1, [], []), box.fs.copy_to_local("/srv/app", Pathname.new(top) / "back")
    assert_equal tree(File.join(top, "app")), tree(File.join(top, "back"))
    assert_equal %w[app back], Dir.children(top).sort
    assert_equal ["/srv/app"], steps.map { _1["path"] }.uniq
  end

  def test_one_file_goes_in_and_comes_back_under_its_own_name
    top = scratch
    File.binwrite(File.join(top, "in.bin"), "\xFF\x00data".b)
    File.chmod(0o640, File.join(top, "in.bin"))
    box = holding("".b, 1)
    assert_equal Heaven::SandboxCopy.new(1, [], []), box.upload(File.join(top, "in.bin"), "in.bin")
    assert_equal 1, box.download("in.bin", File.join(top, "deeper", "out.bin")).files
    assert_equal ["640", "\xFF\x00data".b], tree(top)["deeper/out.bin"]
  end

  def test_nothing_is_written_outside_the_target_whatever_the_stream_and_the_links_in_it_say
    pax = ->(records) { [FILE, "a", "x", records] }
    cases = {
      "a way up" => [TOP, [FILE, "../evil", "x"]],
      "a way up from below" => [TOP, [FOLDER, "a", ""], [FILE, "a/../../evil", "x"]],
      "a name of its own" => [TOP, [FILE, "/tmp/evil", "x"]],
      "a long name that climbs" => [TOP, pax[{ "path" => "../#{"e" * 120}" }]],
      "a file through a link of the stream" => [TOP, [LINK, "a", "../outside"], [FILE, "a/evil", "x"]],
      "a name that turns into a link" => [TOP, [FOLDER, "a", ""], [LINK, "a", "../outside"], [FILE, "a/evil", "x"]],
      "a link as the target itself" => [[LINK, ".", "outside"]],
      "a hard link" => [TOP, ["1", "a", "../outside/kept"]],
      "a device" => [TOP, ["3", "tty", ""]],
      "a pipe" => [TOP, ["6", "fifo", ""]],
      "a global header" => [TOP, ["g", "all", ""]],
      "a long name of another kind" => [TOP, ["L", "././@LongLink", ""]],
      "a sparse file" => [TOP, pax[{ "GNU.sparse.major" => "1", "GNU.sparse.minor" => "0" }]],
      "a name with a zero byte" => [TOP, pax[{ "path" => "a\0b" }]],
      "a time that never ends" => [TOP, pax[{ "mtime" => "1e999999999" }]],
      "the same name twice" => [TOP, [FILE, "a", "x"], [FILE, "a", "y"]],
      "a link where a folder has files" => [TOP, [FILE, "new", "x"], [LINK, "full", "../outside"]],
      "fewer files than were promised" => [TOP, [FILE, "new", "x"], [FOLDER, "b", ""]],
      "a damaged header" => [TOP, [FILE, "new", "x"]]
    }
    whole = stream([TOP, [FILE, "new", "x" * 5000]])
    raw = { "a stream that was cut short" => whole.byteslice(0, whole.bytesize / 2), "no gzip at all" => "plain text".b }
    (cases.keys + raw.keys).each do |what|
      top = scratch
      Dir.mkdir(File.join(top, "outside"))
      File.write(File.join(top, "outside", "kept"), "x")
      FileUtils.mkdir_p(File.join(top, "target", "full"))
      File.write(File.join(top, "target", "full", "mine"), "x")
      before = tree(top)
      items = cases[what]
      content = raw[what] || stream(items, damaged: what == "a damaged header")
      files = items ? items.count { _1[0] != FOLDER } + (what.start_with?("fewer") ? 1 : 0) : 1
      error = assert_raises(Heaven::Error, what) { holding(content, files).download("app", File.join(top, "target")) }
      assert_equal "file_refused", error.code, "#{what}: #{error.message}"
      assert_equal before, tree(top), what
    end

    # Links that are in the target already are replaced, not followed.
    top = scratch
    Dir.mkdir(File.join(top, "outside"))
    File.write(File.join(top, "outside", "kept"), "x")
    before = tree(File.join(top, "outside"))
    target = File.join(top, "target")
    Dir.mkdir(target)
    File.symlink("../outside", File.join(target, "a"))
    File.symlink("../outside/kept", File.join(target, "b"))
    items = [TOP, [FOLDER, "a", ""], [FILE, "a/kept", "new"], [FILE, "b", "new"], [LINK, "c", "../outside/kept"]]
    holding(stream(items), 3).download("app", target)
    assert_equal before, tree(File.join(top, "outside"))
    assert_equal({ "a" => ["755", "/"], "a/kept" => ["644", "new"], "b" => ["644", "new"], "c" => "../outside/kept" }, tree(target))
  end

  def test_a_link_in_the_local_folder_is_sent_as_a_link_and_never_followed
    top = scratch
    Dir.mkdir(File.join(top, "outside"))
    File.write(File.join(top, "outside", "secret"), "x")
    Dir.mkdir(File.join(top, "app"))
    File.symlink("../outside", File.join(top, "app", "away"))
    box = holding("".b, 1)
    assert_equal Heaven::SandboxCopy.new(1, [], []), box.upload(File.join(top, "app"), "app")
    target = File.join(top, "back")
    box.download("app", target)
    assert_equal({ "away" => "../outside" }, tree(target))
  end

  def test_a_copy_that_the_sandbox_did_not_finish_is_an_error
    top = scratch
    File.write(File.join(top, "a"), "x")
    File.write(File.join(top, "b"), "y")
    box = holding("".b, 1)
    error = assert_fails(code: "file_refused") { box.upload(top, "app") }
    assert_match(/the sandbox wrote 1 of 2 files/, error.message)

    seen = @fake.seen.size
    assert_raises(Errno::ENOENT) { box.upload(File.join(top, "missing"), "app") }
    assert_equal seen, @fake.seen.size, "it sent something"

    error = assert_fails(code: "file_refused") { holding(stream([TOP]), 0).download("app", File.join(top, "a")) }
    assert_match(/is not a folder/, error.message)
    assert_equal "x", File.read(File.join(top, "a"))
  end

  def test_a_copy_that_is_stopped_tells_the_sandbox_and_changes_nothing_here
    top = scratch
    File.binwrite(File.join(top, "big"), Random.new(1).bytes(3 * CHUNK))
    %w[upload download].each do |how|
      arrived = Queue.new
      release = Queue.new
      client, @fake = serve do |r|
        next sandbox("running") if r.method == "GET"

        if r.json["transfer"]["step"] == "chunk"
          arrived << true
          release.pop
        end
        [200, { run: "r", size: 0, offset: 0, data: "", growing: false, files: 1 }]
      end
      box = client.sandboxes.get("s")
      target = File.join(top, "back")
      thread = Thread.new { how == "upload" ? box.upload(File.join(top, "big"), "big") : box.download("big", target) }
      thread.report_on_exception = false
      arrived.pop
      thread.raise(Timeout::Error, "stopped")
      assert_raises(Timeout::Error) { thread.join(10) || flunk("#{how} went on") }
      8.times { release << true }
      assert_aborted(how)
      assert_equal ["big"], Dir.children(top), how
    end
  end

  # Every order in which the sandbox can see the end of a copy whose four chunks
  # are on their way: the network holds the last few until the abort has
  # overtaken them.
  def test_an_abort_does_not_wait_for_the_chunks_that_are_on_their_way
    top = scratch
    big = File.join(top, "big")
    bytes = Random.new(1).bytes(3 * CHUNK)
    File.binwrite(big, bytes)
    { "upload" => ->(box) { box.upload(big, "big") }, "download" => ->(box) { box.download("big", File.join(top, "back")) },
      "fs.write" => ->(box) { box.fs.write("/work/a", bytes) }, "fs.read" => ->(box) { box.fs.read("/work/a") } }.each do |how, call|
      [["stopped", 0..AT_ONCE], ["refused", 0...AT_ONCE]].each do |ending, counts|
        counts.each do |late|
          what = "#{how}, #{ending}, #{late} late"
          sent, arrived, first, aborted = Array.new(4) { Queue.new }
          client, @fake = serve do |r|
            next looking.call(r) || sandbox("running") unless r.path.end_with?("/transfer")

            step = r.json["transfer"]
            if step["step"] == "chunk"
              # The sandbox holds it until the abort. Its answer is lost then, so
              # a copy that went on would send it again.
              arrived << true
              next (step["offset"].zero? ? first : aborted).pop(timeout: 10) || :drop
            end
            [first, aborted].each(&:close) if step["step"] == "abort"
            [200, { run: "r", size: 0, offset: 0, data: "", growing: false, files: 1 }]
          end
          @fake.network = lambda do |r|
            offset = r.json&.dig("transfer", "offset")
            next if offset.nil?

            sent << true
            aborted.pop(timeout: 10) if offset >= (AT_ONCE - late) * CHUNK
          end
          box = client.sandboxes.get("s")
          threads = ThreadGroup.new # The copy's own threads are in it too.
          copy = Thread.new do
            threads.add(Thread.current)
            call.call(box)
          end
          copy.report_on_exception = false
          AT_ONCE.times { assert sent.pop(timeout: 10), what }
          (AT_ONCE - late).times { assert arrived.pop(timeout: 10), what }
          ending == "stopped" ? copy.raise(Timeout::Error, "stopped") : first << refusal(409, "file_refused")
          error = assert_raises(Timeout::Error, Heaven::Error, what) { copy.join(10) || flunk("#{what} went on") }
          # It is why the copy ended, and not what became of the other chunks.
          assert_equal ending == "stopped" ? "stopped" : "Refused with file_refused.", error.message, what
          late.times { assert arrived.pop(timeout: 10), what }
          threads.list.each { assert _1.join(10), what }
          assert_equal ["start", *["chunk"] * (AT_ONCE - late), "abort", *["chunk"] * late], steps.map { _1["step"] }, what
          assert_aborted(what)
          assert_equal ["big"], Dir.children(top), what
        end
      end
    end
  end
end
