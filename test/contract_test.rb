# frozen_string_literal: true

require_relative "test_helper"

# The public calls against the examples that heaven-sdkgen writes beside
# every SDK: what goes out for them, and what comes back from their answers.
class ContractTest < HeavenTest
  CONTRACT = Heaven.const_get(:Contract)
  FIXTURE = JSON.parse(File.read(File.expand_path("contract.json", __dir__), encoding: "UTF-8"))
  CASES = FIXTURE["cases"]
  # What a newer Heaven could add to an answer.
  FUTURE = { "from_the_future" => { "a" => [1, nil] } }.freeze

  def self.labels(text) = text&.split(",")&.to_h { _1.split(":", 2) }

  # The public call for each operation. +box+ is sandbox sb_example.
  CALLS = {
    "project_info" => ->(api, **) { api.project },
    "list" => ->(api, state: nil, label: nil, **) { api.list(state: state&.split(","), labels: ContractTest.labels(label)) },
    "status" => ->(api, ids:, **) { api.get(ids["sandbox"]) },
    "run" => ->(api, ids:, **) { api.get_run(ids["run"]) },
    "create" => ->(api, ids:, box:, name: nil, **fields) { api.create(name, **fields, wait: false) },
    "snapshot" => ->(_, box:, snapshot:, **) { box.snapshot(snapshot) },
    "snapshots" => ->(api, **) { api.snapshots },
    "delete_snapshot" => ->(api, ids:, **) { api.delete_snapshot(ids["snapshot"]) },
    "fork" => ->(_, ids:, box:, name: nil, source_run: nil, **fields) { box.fork(name, **fields, wait: false) },
    "stop" => ->(_, box:, **) { box.stop },
    "start" => ->(_, ids:, box:, **fields) { box.start(**fields, wait: false) },
    "pause" => ->(_, box:, **) { box.pause(wait: false) },
    "resume" => ->(_, ids:, box:, **fields) { box.resume(**fields, wait: false) },
    "update" => ->(_, ids:, box:, **fields) { box.update(**fields) },
    "cancel" => ->(_, box:, **) { box.cancel },
    "delete" => ->(_, box:, **) { box.delete },
    "exec" => lambda do |_, ids:, box:, command:, stdin: nil, encoding: nil, job: nil, **fields|
      box.exec(command, **fields, stdin: encoding ? stdin.unpack1("m0") : stdin, wait: false)
    end,
    "result" => ->(_, ids:, box:, **) { box.result(ids["job"]) },
    "logs" => ->(_, ids:, box:, after:, **) { box.logs(ids["job"], after: after) },
    "jobs" => ->(_, box:, **) { box.jobs.list.to_a },
    "cancel_job" => ->(_, ids:, box:, force:, **) { box.result(ids["job"]).cancel(force: force, wait: false) },
    "upload" => ->(_, box:, path:, content:, **) { box.write_file(path, content) },
    "download" => ->(_, box:, path:, **) { box.read_file(path) },
    "preview" => ->(_, ids:, box:, port:, **fields) { box.preview(port, **fields) },
    "previews" => ->(_, box:, **) { box.previews },
    "withdraw" => ->(_, box:, name:, revision:, **) { box.withdraw(name, revision) },
    "wallet" => ->(api, **) { api.wallet },
    "storage" => ->(_, box:, **) { box.storage },
    "transfer" => ->(_, box:, transfer:, run: nil, data: nil, **) { box.transfer(transfer, run: run, data: data&.unpack1("m0")) },
    "fs_list" => ->(_, box:, path:, **) { box.fs.list(path) },
    "fs_stat" => ->(_, box:, path:, **) { box.fs.stat(path) },
    "fs_exists" => ->(_, box:, path:, **) { box.fs.exist?(path) },
    "fs_search" => ->(_, box:, path:, query:, **) { box.fs.search(path, query) },
    "fs_mkdir" => ->(_, ids:, box:, path:, **fields) { box.fs.mkdir(path, **fields) },
    "fs_remove" => ->(_, box:, path:, **) { box.fs.remove(path) },
    "fs_rename" => ->(_, box:, path:, to:, **) { box.fs.rename(path, to) },
    "fs_edit" => ->(_, ids:, box:, path:, old_text:, new_text:, **fields) { box.fs.edit(path, old_text, new_text, **fields) },
    # Input before +offset+ goes first, in a request of its own.
    "input" => lambda do |_, box:, offset:, data: nil, **|
      job = box.exec("cat", stdin_open: true, wait: false)
      job.write_stdin("x" * offset) if offset.positive?
      if data.nil? then job.close_stdin
      elsif data.empty? then job.stdin_status
      else job.write_stdin(data.unpack1("m0"))
      end
    rescue Heaven::Error => e
      e
    end
  }.freeze
  # Operations without a public method. A new one fails the test until it is
  # in one of the two.
  WITHOUT = %w[templates].freeze
  # The SDK sends all of the input with the command or keeps it open.
  BOTH_INPUTS = ->(example) { example["operation"] == "exec" && example["fields"]["stdin_open"] && example["fields"].key?("stdin") }
  OFFERED = CASES.reject { WITHOUT.include?(_1["operation"]) || BOTH_INPUTS[_1] }
  PAGES = %w[fs_list fs_search].freeze
  # These go out without a key: what only reads, also with a POST, and the
  # parts of an input, which say where they belong.
  KEYLESS = FIXTURE["operations"].select { _1["idempotency"] == "read" }.map { _1["operation"] }.push("input").freeze

  # What the SDK chooses by itself. It sends wait_seconds only in a wait.
  def expected(example)
    request = example["request"]
    query = request["query"].except("wait_seconds")
    body = request["body"]&.except("wait_seconds")
    case example["operation"]
    when "list", "jobs" then query["limit"] = "200"
    when "delete" then query["wait_seconds"] = "20" # The only one here that waits in its own request.
    when "snapshot", "fork" then body["source_run"] = "run_example"
    when "preview" then body["visibility"] ||= "private"
    when "exec" then body.delete("job") # The idempotency key is the job's ID.
    when *PAGES then body["limit"] = 200
    # It ends the input in a request of its own, and always says all three.
    when "input" then body = { "data" => "", "end" => !body.key?("data"), "offset" => body["offset"] }.merge(body.slice("data"))
    end
    { "method" => request["method"], "path" => request["path"], "query" => query, "body" => body, "content" => request["content"] }
  end

  def reply(example)
    return [200, example["answer_bytes"].unpack1("m0")] if example["answer_bytes"]

    answer = example["answer"].merge(FUTURE)
    # Read one page, and nothing after it.
    answer["next_cursor"] = nil if answer.key?("next_cursor")
    answer.delete("next") if PAGES.include?(example["operation"])
    [example["status"], answer]
  end

  # What a call returns for the answer of the example, the request that it is
  # for, and how many requests the call made from there on.
  def call(example, **fields)
    first = CASES.find { _1["operation"] == "status" }["answer"].merge("sandbox" => "sb_example", "run" => "run_example", "state" => "stopped")
    job = CASES.find { _1["operation"] == "result" }["answer"]
    before = [[200, first]]
    before << [200, job] if example["operation"] == "cancel_job"
    # A cursor comes from the page before.
    before << [200, { sandboxes: [], next_cursor: fields[:cursor] }] if example["operation"] == "list" && fields[:cursor]
    before << [200, { sandbox: "sb_example", jobs: [], next_cursor: fields[:cursor] }] if example["operation"] == "jobs" && fields[:cursor]
    before << [200, { sandbox: "sb_example", entries: [], next: fields[:cursor] }] if PAGES.include?(example["operation"]) && fields[:cursor]
    if example["operation"] == "input"
      before << [202, job.merge("state" => "running")]
      before << [200, taken(fields[:offset])] if fields[:offset].positive?
      rest = [[200, taken(ends(example))]] if short?(example)
    end
    client, fake = serve(*before, reply(example), *rest)
    box = client.sandboxes.get("sb_example")
    result = CALLS.fetch(example["operation"]).call(client.sandboxes, ids: example["ids"], box: box, **fields)
    [result, fake.seen[before.size], fake.seen.size - before.size]
  end

  def taken(offset, closed: false) = { sandbox: "s", job: "j", offset: offset, closed: closed }

  # Where the input of an example ends.
  def ends(example) = example["fields"]["offset"] + example["fields"]["data"].to_s.unpack1("m0").bytesize

  # Whether an open input took less than the example sent, so that the rest
  # goes after it.
  def short?(example) = example["operation"] == "input" && !example["answer"]["closed"] && example["answer"]["offset"] < ends(example)

  def fields(example)
    given = example["fields"].except("wait_seconds").transform_keys(&:to_sym)
    given[:content] = example["request"]["content"].unpack1("m0") if example["request"]["content"]
    given
  end

  def test_every_operation_has_a_public_call_or_is_known_to_have_none
    assert_equal FIXTURE["operations"].map { _1["operation"] }.sort, (CALLS.keys + WITHOUT).sort
  end

  def test_public_calls_send_the_requests_of_the_examples
    OFFERED.each do |example|
      what = "#{example['operation']}, #{example['name']}"
      _, seen, count = call(example, **fields(example))
      raw = example["request"]["content"]
      sent = { "method" => seen.method, "path" => seen.path, "query" => seen.query, "body" => raw ? nil : seen.json,
               "content" => raw && [seen.body].pack("m0") }
      assert_equal expected(example), sent, what
      assert_equal short?(example) ? 2 : 1, count, what
      assert_equal KEYLESS.include?(example["operation"]), seen.key.nil?, what
      assert_equal ["application/json", "Bearer project-key"], seen.headers.values_at("accept", "authorization"), what
    end
    assert_equal CALLS.keys.sort, OFFERED.map { _1["operation"] }.uniq.sort
  end

  def test_input_given_with_a_command_whose_input_stays_open_is_refused
    given = CASES.select(&BOTH_INPUTS).map { fields(_1).slice(:command, :stdin, :stdin_open) }
    [*given, { command: "cat", stdin: "", stdin_open: true }].each do |fields|
      client, fake = serve(sandbox("running"))
      box = client.sandboxes.get("s")
      error = assert_raises(ArgumentError) { box.exec(fields[:command], **fields.except(:command), wait: false) }
      assert_match(/Set either stdin, .* or stdin_open\./, error.message)
      assert_equal 1, fake.seen.size
    end
  end

  def test_answers_keep_every_field_that_heaven_sent
    OFFERED.each do |example|
      what = "#{example['operation']}, #{example['name']}"
      result, = call(example, **fields(example))
      answer = reply(example)[1]
      case result
      when Heaven::Sandbox
        assert_equal answer, result.status, what
        assert_equal answer.values_at("sandbox", "name", "state", "run", "labels", "created_at"),
                     [result.id, result.name, result.state, result.run, result.labels, result.created_at], what
        assert_equal [answer["reason"]&.values_at("code", "message")], [result.reason&.to_h&.values], what
      when Heaven::SandboxJob
        assert_equal answer.values_at("job", "state", "exit_code", "truncated", "next"),
                     [result.id, result.state, result.exit_code, result.truncated, result.next], what
        bytes = %w[stdout stderr].map { answer["encoding"] == "base64" ? answer[_1].unpack1("m0") : answer[_1].b }
        assert_equal bytes, [result.stdout_raw, result.stderr_raw], what
      when Hash
        answer["data"] = answer["data"].unpack1("m0") if answer["data"]
        assert_equal answer, result, what
      when Array
        list = answer[{ "list" => "sandboxes", "fs_list" => "entries", "fs_search" => "entries" }.fetch(example["operation"], example["operation"])]
        assert_equal list, result.map { |one| plain(one) }, what
      when Heaven::SandboxEntry then assert_equal answer["entry"], plain(result), what
      when Heaven::SandboxStdin then assert_equal answer.slice("offset", "closed"), plain(result), what
      when Heaven::Error then assert_equal ["stdin_closed", true], [result.code, answer["closed"]], what
      when Integer then assert_equal example["operation"] == "input" ? ends(example) : answer["bytes"], result, what
      else assert_equal [answer.is_a?(Hash) ? answer.values_at("withdrawn", "exists", "sha256").compact.first : answer], [result], what
      end
    end
  end

  def plain(value)
    case value
    when Heaven::Sandbox then value.status
    when Heaven::SandboxJobSummary then { "job" => value.id, "submitted_at" => value.submitted_at, "expired" => value.expired }
    when Data then value.to_h.transform_keys(&:to_s)
    else value
    end
  end

  def test_nil_is_left_out_and_0_false_and_an_empty_hash_are_sent
    zero = { idle_timeout_seconds: 0, stop_after_seconds: 0 }
    choices = {
      ["create", ->(api, _, **o) { api.create(wait: false, **o) }] =>
        { **zero, budget_micros: 0, queue_timeout_seconds: 0, nested: false, labels: {} },
      ["get_or_create", ->(api, _, **o) { api.get_or_create("web", wait: false, **o) }] =>
        { **zero, budget_micros: 0, queue_timeout_seconds: 0, nested: false, labels: {} },
      ["fork", ->(_, box, **o) { box.fork(wait: false, **o) }] => { **zero, queue_timeout_seconds: 0, labels: {} },
      ["start", ->(_, box, **o) { box.start(wait: false, **o) }] => { **zero, queue_timeout_seconds: 0, discard_memory: false },
      ["resume", ->(_, box, **o) { box.resume(wait: false, **o) }] => { **zero, queue_timeout_seconds: 0 },
      ["update", ->(_, box, **o) { box.update(**o) }] => zero,
      ["exec", ->(_, box, **o) { box.exec("true", wait: false, **o) }] => { env: {}, stdin: "", cwd: "", execution_timeout_seconds: 0 },
      ["open input", ->(_, box, **o) { box.exec("cat", stdin_open: true, wait: false, **o) }] => { stdin_timeout_seconds: 0 },
      ["mkdir", ->(_, box, **o) { box.fs.mkdir("/work/a", **o) }] => { parents: false },
      ["preview", ->(_, box, **o) { box.preview(1, **o) }] => { expires_in_seconds: 0 }
    }
    choices.each do |(name, call), given|
      client, fake = serve do |r|
        next refusal(404, "not_found") if r.line == "GET /v2/sandboxes/web"

        case r.path
        when %r{/exec\z} then job("running")
        when %r{/previews\z} then [200, { name: "p", port: 1, visibility: "private", revision: 1, active: true, pending: false }]
        else sandbox("running")
        end
      end
      api = client.sandboxes
      box = api.get("s")
      call.call(api, box, **given)
      chosen = fake.seen.last.json
      call.call(api, box, **given.transform_values { nil })
      left = fake.seen.last.json
      call.call(api, box)
      assert_equal left, fake.seen.last.json, name
      assert_equal given.transform_keys(&:to_s), chosen.slice(*given.keys.map(&:to_s)), name
      assert_empty left.keys & given.keys.map(&:to_s), name
      assert_equal left, chosen.except(*given.keys.map(&:to_s)), name
    end

    # An older Heaven refuses a field that it does not know.
    client, fake = serve(sandbox("running"), job("running"))
    client.sandboxes.get("s").exec("true", stdin_open: false, wait: false)
    assert_equal({ "command" => "true" }, fake.seen.last.json)
  end

  # A Heaven from before a field leaves it out. The first answers of the v2 API
  # had no times of a command, and an older one no address of a preview. Only
  # the calls for files and open input, which came later, insist on every field.
  def test_an_answer_of_an_older_heaven_is_read_as_before
    box = { sandbox: "s", name: "web", state: "running", reason: nil, run: "r", size: "small", nested: false, labels: { team: "web" }, protected: false,
            created_at: "2026-12-21T20:15:38Z" }
    ended = { sandbox: "s", job: "j", state: "finished", reason: nil, exit_code: 0, stdout: "Linux\n", stderr: "", encoding: "utf-8", truncated: false,
              stdout_bytes: 6, stderr_bytes: 0, next: "6" }
    preview = { name: "p", port: 80, visibility: "public", revision: 1, url: "https://p.runtime.example/" }
    client, fake = serve([200, box], [200, { sandboxes: [box, { sandbox: "a", state: "paused" }] }], *Array.new(3) { [200, ended] },
                         [200, { sandbox: "s", job: "j", state: "cancelled", reason: { code: "sandbox_stopped", message: "It stopped." }, stdout: "x", stderr: "" }],
                         [200, { previews: [preview] }], [200, { run: "r", offset: 0, size: 1, data: "eA==" }], [202, { sandbox: "s", state: "stopping" }])
    api = client.sandboxes
    got = api.get("s")
    assert_equal ["s", "running", "r", { "team" => "web" }, nil, nil], [got.id, got.state, got.run, got.labels, got.reason, got.restarted_at]
    # Without a cursor there are no more pages.
    assert_equal([%w[s running], %w[a paused]], api.list.map { [_1.id, _1.state] })
    assert_equal 2, fake.seen.size
    [got.exec("uname"), got.result("j"), api.reconnect(sandbox: "s", job: "j")].each do |job|
      assert_equal ["j", "s", "finished", 0, "Linux\n", false, "6"], [job.id, job.sandbox_id, job.state, job.exit_code, job.stdout_raw, job.truncated, job.next]
    end
    least = got.result("j")
    assert_equal ["cancelled", "sandbox_stopped", nil, "x"], [least.state, least.reason.code, least.exit_code, least.stdout_raw]
    assert_equal ["https://p.runtime.example"], got.previews.map { _1["origin"] }
    assert_equal "x", got.transfer({ id: "t", direction: "download", step: "chunk", path: "a", offset: 0 }, run: "r")["data"]
    stopping = got.stop(wait: false)
    assert_equal ["stopping", nil], [stopping.state, stopping.run]
  end

  # A field that the contract gains must not be out of a caller's reach.
  def test_every_field_of_the_contract_is_an_option_or_set_by_the_sdk
    own = { create: %i[wait_seconds], fork: %i[wait_seconds source_run], start: %i[wait_seconds], resume: %i[wait_seconds],
            stop: %i[wait_seconds], pause: %i[wait_seconds], update: [], cancel_job: %i[wait_seconds], delete: %i[wait_seconds],
            exec: %i[wait_seconds encoding job], preview: [], logs: %i[wait_seconds], list: %i[limit cursor label],
            input: %i[end offset], fs_list: %i[limit cursor], fs_search: %i[limit cursor], fs_stat: [], fs_exists: [], fs_mkdir: [],
            fs_remove: [], fs_rename: [], fs_edit: [], jobs: %i[limit cursor] }
    named = { cancel_job: [Heaven::SandboxJob, :cancel], jobs: [Heaven::SandboxJobs, :list], input: [Heaven::SandboxJob, :write_stdin], fs_exists: [Heaven::SandboxFiles, :exist?] }
    own.each do |operation, set|
      type, name = named.fetch(operation) do
        next [Heaven::SandboxFiles, operation[3..].to_sym] if operation.start_with?("fs_")

        [%i[create list].include?(operation) ? Heaven::Sandboxes : Heaven::Sandbox, operation]
      end
      ids = FIXTURE["operations"].find { _1["operation"] == operation.to_s }["path"].scan("{").size
      contract = CONTRACT.method("#{operation}_request").parameters.drop(ids).map(&:last)
      assert_empty contract - set - type.instance_method(name).parameters.map(&:last), operation
    end
    client, fake = serve
    assert_raises(ArgumentError) { client.sandboxes.get_or_create("web", wait_seconds: 1) }
    assert_raises(ArgumentError) { client.sandboxes.get_or_create("web", sizes: "small") }
    assert_empty fake.seen
  end

  def test_every_refusal_is_raised_with_its_details_and_goes_again_only_if_heaven_says_so
    FIXTURE["refusals"].each do |example|
      client, fake = serve { [example["status"], { "error" => example["answer"]["error"].merge(FUTURE) }] }
      problem = example["answer"]["error"]
      error = assert_raises(Heaven::Error, example["name"]) { client.sandboxes.create("web", idempotency_key: "mine") }
      # Heaven can have accepted a change before a 503, too.
      unknown = problem["code"] == "outcome_unknown" || problem["outcome_unknown"] == true || example["status"] == 503
      assert_equal [example["status"], "mine", unknown], [error.status, error.idempotency_key, error.outcome_unknown?], example["name"]
      problem.except("idempotency_key", "outcome_unknown").each { |name, value| assert_equal value, error.public_send(name), "#{example['name']}: #{name}" }
      %w[field permission state run limit missing_micros retry_after_seconds].each do |name|
        assert_nil error.public_send(name), "#{example['name']}: #{name}" unless problem.key?(name)
      end
      assert_equal example["again"] ? 6 : 1, fake.seen.size, example["name"]
      assert_equal [1, 1], [fake.seen.map(&:key).uniq.size, fake.seen.map(&:body).uniq.size], example["name"]
      assert_equal example["known"], CONTRACT::PROBLEM_CODES.key?(problem["code"])
    end
  end

  def test_a_state_or_reason_that_the_sdk_does_not_know_is_kept_and_not_waited_for
    client, fake = serve(sandbox("hibernating", reason: { code: "winter", message: "It is cold.", until: "spring" }, restarted_at: "2026-12-22T14:02:05Z"),
                         job("melting", exit_code: 0))
    box = client.sandboxes.get("s")
    assert_equal ["hibernating", "winter", "2026-12-22T14:02:05Z"], [box.state, box.reason.code, box.restarted_at]
    assert_equal "spring", box.status["reason"]["until"]
    assert_same box, box.wait
    assert_equal "melting", box.result("j").wait.state
    assert_equal 2, fake.seen.size
  end

  def test_an_answer_that_lacks_what_the_sdk_needs_is_an_error_and_never_a_guess
    half = ->(answer, name) { [200, answer[1].except(name)] }
    { sandbox: ->(api, _) { api.get("s") }, state: ->(api, _) { api.get_run("r") } }.each do |name, call|
      client, = serve(sandbox("running"), half[sandbox("running"), name])
      assert_raises(KeyError, name) { call[client.sandboxes, client.sandboxes.get("s")] }
    end
    %i[job state stdout stderr].each do |name|
      [->(box) { box.result("j") }, ->(box) { box.logs("j") }].each do |call|
        client, = serve(sandbox("running"), half[job("finished"), name])
        assert_raises(KeyError, name) { call[client.sandboxes.get("s")] }
      end
    end

    # A change was accepted then, so its error has what finds it again.
    started = %i[job state stdout stderr].to_h { |name| [half[job("finished"), name], ->(box, k) { box.exec("true", idempotency_key: k) }] }
    { **started, half[sandbox("running"), :state] => ->(box, k) { box.stop(idempotency_key: k) },
      [200, {}] => ->(box, k) { box.write_file("/work/a", "x", idempotency_key: k) },
      [200, { pending: false }] => ->(box, k) { box.withdraw("p", 1, idempotency_key: k) },
      half[sandbox("queued"), :sandbox] => ->(box, k) { box.fork("copy", idempotency_key: k) } }.each do |answer, call|
      client, fake = serve(sandbox("running"), answer)
      box = client.sandboxes.get("s")
      error = assert_fails(code: "no_answer", idempotency_key: "k", outcome_unknown?: true) { call[box, "k"] }
      assert_equal [fake.lines.last.end_with?("/exec") ? "k" : nil], [error.job]
      assert_equal 2, fake.seen.size
    end

    entry = { path: "/work/a", kind: "file", size: 0 }
    pages = [{}, { entries: nil }, *entry.keys.map { { entries: [entry, entry.except(_1)] } }]
    { ->(fs) { fs.list("/work") } => pages, ->(fs) { fs.search("/work", "a") } => pages,
      ->(fs) { fs.stat("/work/a") } => [{}, { entry: nil }, *entry.keys.map { { entry: entry.merge(_1 => nil) } }],
      ->(fs) { fs.exist?("/work/a") } => [{}, { exists: nil }] }.each do |call, answers|
      answers.each do |answer|
        client, = serve(sandbox("running"), [200, answer])
        assert_raises(KeyError, answer.inspect) { call[client.sandboxes.get("s").fs] }
      end
    end

    # How much input arrived is in doubt then, as after a lost answer.
    [taken(1).except(:offset), taken(1).except(:closed), *[nil, -1, "1", 1.0].map { taken(_1) },
     *[nil, "no"].map { taken(1, closed: _1) }].each do |wrong|
      client, = serve(sandbox("running"), job("running"), [200, wrong])
      input = client.sandboxes.get("s").exec("cat", stdin_open: true, wait: false)
      assert_fails(code: "no_answer", job: "j", outcome_unknown?: true) { input.write_stdin("a") }
      assert_fails(code: "stdin_conflict") { input.write_stdin("b") }
    end

    # Nor is an answer that is not an object, or an error without its code.
    [[200, "[]"], [200, "null"], [409, { error: { message: "No code." } }], [409, { error: { code: 1, message: "x" } }]].each do |reply|
      client, = serve(max_retries: 0) { reply }
      assert_fails(code: "no_answer") { client.sandboxes.get("s") }
    end
  end

  def test_a_part_is_as_large_as_the_contract_allows
    input, chunk = %w[input transfer].map { |name| FIXTURE["operations"].find { _1["operation"] == name }["max_bytes"]["data"] }
    client, fake = serve(sandbox("running"), job("running"), [200, taken(input)], [200, taken(input + 1)],
                         [200, { run: "r" }])
    box = client.sandboxes.get("s")
    assert_equal input + 1, box.exec("cat", stdin_open: true, wait: false).write_stdin("x" * (input + 1))
    assert_raises(ArgumentError) { box.transfer({ step: "chunk" }, data: "x" * (chunk + 1)) }
    box.transfer({ step: "chunk" }, data: "x" * chunk)
    assert_equal [input, 1, chunk], fake.seen.last(3).map { _1.json["data"].unpack1("m0").bytesize }
  end

  def test_an_answer_that_heaven_may_hold_gets_that_much_more_time
    client, = serve do |r|
      case r.path
      when %r{/input\z} then [200, taken(1)]
      when %r{/files\z} then [200, r.method == "GET" ? "x" : { bytes: 1 }]
      when %r{/(exec|jobs/)} then job("running")
      when %r{/transfer\z} then [200, { run: "r" }]
      else sandbox(r.method == "DELETE" ? "deleted" : "running")
      end
    end
    given = []
    client.define_singleton_method(:send_once) do |request, key, change, timeout, raw, fresh|
      given << timeout
      super(request, key, change, timeout, raw, fresh)
    end
    box = client.sandboxes.get("s")
    box.read_file("/a")
    box.write_file("/a", "x")
    box.transfer({ step: "start" })
    box.delete
    box.exec("cat", stdin_open: true, wait: false).write_stdin("a")
    assert_equal [60, 90, 90, 60, 80, 60, 70], given
  end

  def test_a_file_call_of_a_callers_own_still_gets_bytes
    client, fake = serve([200, "\x00\xFF".b], [200, { bytes: 1 }])
    assert_equal "\x00\xFF".b, client.request("GET", "/v2/sandboxes/s/files", query: { path: "/a" })
    assert_equal({ "bytes" => 1 }, client.request("POST", "/v2/sandboxes/s/files", query: { path: "/a" }, content: "x"))
    assert_equal %w[GET POST], fake.seen.map(&:method)
    assert_raises(NameError) { Heaven::Contract }
  end
end
