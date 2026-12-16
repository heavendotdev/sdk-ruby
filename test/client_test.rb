# frozen_string_literal: true

require "tmpdir"
require_relative "test_helper"

class ReadsTest < HeavenTest
  def test_list_sends_filters_and_reads_the_page
    with_fake([ok(lobby("computers/view"))]) do |fake|
      page = client(fake).computers.list(pool: "web", states: %w[running failed], shared: false, limit: 50)
      req = fake.seen.first
      assert_equal %w[GET /v1/computer/], [req.method, req.path]
      assert_equal({ "pool" => ["web"], "states" => %w[running failed], "shared" => ["false"], "limit" => ["50"] },
                   req.query)
      assert_equal "Bearer #{KEY}", req.headers["authorization"]
      refute req.headers.key?("idempotency-key")
      assert_equal 2, page.total
      assert_equal %w[my-api my-site], page.computers.map(&:name)
      assert_equal "my-site@heaven.dev", page.computers[1].ssh_dest
      assert_equal "running", page.computers[1].state
      assert_nil page.next
    end
  end

  def test_each_reads_page_after_page
    all = lobby("computers/view")
    first = all.merge("computers" => all["computers"][0, 1], "next" => "my-api")
    second = all.merge("computers" => all["computers"][1..])
    with_fake([ok(first), ok(second)]) do |fake|
      names = client(fake).computers.each(page_size: 1, pool: "web").map(&:name)
      assert_equal %w[my-api my-site], names
      refute fake.seen[0].query.key?("after")
      assert_equal ["my-api"], fake.seen[1].query["after"]
      assert_equal ["web"], fake.seen[1].query["pool"]
      assert_equal ["1"], fake.seen[1].query["limit"]
    end
  end

  def test_get_reads_one_computer_with_its_operations
    op = lobby("operations/read")["operation"]
    inspect = {
      "computer" => { "state" => "running", "pool_name" => "web", "ssh_dest" => "my-site@heaven.dev",
                      "url" => "https://my-site.heaven.dev",
                      "computer" => { "id" => op["computer_id"], "name" => "my-site" } },
      "operations" => [op], "withheld" => ["mail"]
    }
    with_fake([ok(inspect)]) do |fake|
      got = client(fake).computers.get("my-site")
      assert_equal({ "computer" => ["my-site"] }, fake.seen.first.query)
      assert_equal ["my-site", "running", "web", op["computer_id"]], [got.name, got.state, got.pool, got.id]
      assert got.operations.first.complete?
      assert_equal ["mail"], got.withheld
    end
  end

  def test_get_of_a_missing_computer_raises_not_found
    with_fake([refusal(404, kind: "not_found", message: "No such Computer of yours.")]) do |fake|
      e = assert_raises(Heaven::NotFoundError) { client(fake).computers.get("nope") }
      assert_equal 404, e.status
      assert_equal 1, fake.seen.size
    end
  end

  def test_gzipped_answers_are_read
    big = lobby("computers/view")
    big["computers"] *= 3 # past 1 KiB, where the lobby gzips
    with_fake([ok(big)]) do |fake|
      page = client(fake).computers.list
      assert_includes fake.seen.first.headers["accept-encoding"], "gzip"
      assert_equal 6, page.computers.size
    end
  end

  def test_a_read_whose_answer_is_lost_is_sent_again
    with_fake([[200, FakeHeaven::DROP], ok(lobby("computers/view"))]) do |fake|
      assert_equal 2, client(fake).computers.list.total
      assert_equal 2, fake.seen.size
    end
  end

  def test_a_read_cut_short_is_sent_again
    with_fake([[200, [FakeHeaven::CUT, { "version" => 1, "data" => lobby("computers/view") }]],
               ok(lobby("computers/view"))]) do |fake|
      assert_equal 2, client(fake).computers.list.total
      assert_equal 2, fake.seen.size
    end
  end

  def test_a_proxy_error_on_a_read_is_unavailable_once_retries_run_out
    with_fake([[502, "<html>bad gateway</html>"]] * 3) do |fake|
      c = client(fake)
      e = assert_raises(Heaven::UnavailableError) { c.computers.list }
      assert_equal 502, e.status
      assert_equal 3, fake.seen.size
      assert_equal [0.5, 1.0], @slept
    end
  end
end

class CreateTest < HeavenTest
  def test_create_sends_a_request_id_and_answers_the_operation
    with_fake([ok(lobby("computers/create"))]) do |fake|
      got = client(fake).computers.create("my-site", pool: "web", tags: ["blog"])
      req = fake.seen.first
      assert_equal %w[POST /v1/computer/create], [req.method, req.path]
      assert_equal({ "name" => "my-site", "pool" => "web", "tags" => ["blog"] }, req.json)
      assert_match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/, req.headers["idempotency-key"])
      assert_equal "application/json", req.headers["content-type"]
      assert_equal "accepted", got.operation.state
      assert_equal "create-my-site", got.request_id
      assert_equal "my-site@heaven.dev", got.ssh_dest
    end
  end

  def test_a_lost_create_is_sent_again_with_the_callers_request_id
    with_fake([[200, FakeHeaven::DROP], [503, "<html>proxy</html>"], ok(lobby("computers/create"))]) do |fake|
      got = client(fake).computers.create("my-site", request_id: "my-create-42")
      assert_equal ["my-create-42"] * 3, fake.seen.map { _1.headers["idempotency-key"] }
      assert_equal "my-site", got.name
    end
  end

  def test_heavens_unknown_on_a_create_is_sent_again_with_the_same_id
    unknown = refusal(503, kind: "unknown", message: "The outcome is unknown.", request_id: "rid-1")
    with_fake([unknown, ok(lobby("computers/create"))]) do |fake|
      client(fake).computers.create("my-site", request_id: "rid-1")
      assert_equal %w[rid-1 rid-1], fake.seen.map { _1.headers["idempotency-key"] }
    end
  end

  def test_an_unknown_create_raises_with_its_request_id_and_the_same_id_answers_it_later
    with_fake([[200, FakeHeaven::DROP]] * 3 + [ok(lobby("computers/create"))]) do |fake|
      c = client(fake)
      e = assert_raises(Heaven::UnknownOutcomeError) { c.computers.create("my-site", request_id: "rid-7") }
      assert_nil e.status
      assert_equal "rid-7", e.request_id
      assert_includes e.message, "rid-7"
      assert_equal "my-site", c.computers.create("my-site", request_id: e.request_id).name
      assert_equal ["rid-7"] * 4, fake.seen.map { _1.headers["idempotency-key"] }
    end
  end

  def test_a_generated_request_id_is_on_the_error
    with_fake([[200, FakeHeaven::DROP]] * 3) do |fake|
      e = assert_raises(Heaven::UnknownOutcomeError) { client(fake).computers.create("my-site") }
      assert_equal fake.seen.first.headers["idempotency-key"], e.request_id
      assert_equal 1, fake.seen.map { _1.headers["idempotency-key"] }.uniq.size
    end
  end

  def test_a_refused_create_is_raised_once_with_its_fields
    taken = refusal(409, kind: "conflict", message: "The name my-site is taken.", request_id: "rid-2")
    with_fake([taken]) do |fake|
      e = assert_raises(Heaven::ConflictError) { client(fake).computers.create("my-site", request_id: "rid-2") }
      assert_equal ["conflict", 409, "rid-2", "req-from-fake"], [e.kind, e.status, e.request_id, e.heaven_request_id]
      assert_equal 1, fake.seen.size
    end
  end

  def test_create_refuses_what_makes_several_and_bad_request_ids_before_sending
    with_fake do |fake|
      c = client(fake)
      assert_raises(ArgumentError) { c.computers.create("a", count: 2) }
      assert_raises(ArgumentError) { c.computers.create("a", request_id: "") }
      assert_raises(ArgumentError) { c.computers.create("a", request_id: "has space") }
      assert_raises(ArgumentError) { c.computers.create("a", request_id: "x" * 129) }
      assert_empty fake.seen
    end
  end

  def test_create_and_wait_answers_the_finished_operation
    created = lobby("computers/create")
    done = { "operation" => created["operation"].merge("state" => "complete") }
    with_fake([ok(created), ok(done)]) do |fake|
      accepted, op = client(fake).computers.create_and_wait("my-site", pool: "web", timeout: 30)
      assert_equal "my-site", accepted.name
      assert op.complete?
      assert_equal({ "operation" => [created["operation"]["id"]], "wait" => ["true"], "timeout" => ["30s"] },
                   fake.seen[1].query)
    end
  end

  def test_create_and_wait_raises_a_failed_create_with_its_operation
    created = lobby("computers/create")
    failed = { "operation" => created["operation"].merge("state" => "failed", "message" => "The image failed.") }
    with_fake([ok(created), ok(failed)]) do |fake|
      e = assert_raises(Heaven::OperationFailedError) { client(fake).computers.create_and_wait("my-site") }
      assert_equal "failed", e.operation.state
      assert_includes e.message, "The image failed."
      assert_equal created["operation"]["id"], e.operation_id
    end
  end
end

class DeleteTest < HeavenTest
  def test_delete_answers_each_computer_and_does_not_raise_a_partial_refusal
    answer = lobby("computers/delete")
    answer["results"][1].delete("operation")
    answer["results"][1]["error"] = { "kind" => "conflict", "message" => "my-api is being moved." }
    with_fake([ok(answer)]) do |fake|
      got = client(fake).computers.delete("my-site", "my-api", request_id: "del-1")
      req = fake.seen.first
      assert_equal %w[POST /v1/computer/delete], [req.method, req.path]
      assert_equal({ "computers" => %w[my-site my-api] }, req.json)
      assert_equal "del-1", req.headers["idempotency-key"]
      assert_equal ["my-site"], got.accepted.map(&:computer)
      assert_instance_of Heaven::ConflictError, got.failed.first.error
      assert_includes got.recovery, "12 hours"
    end
  end

  def test_delete_needs_a_computer
    with_fake do |fake|
      assert_raises(ArgumentError) { client(fake).computers.delete }
      assert_empty fake.seen
    end
  end
end

class ExecTest < HeavenTest
  def test_exec_answers_output_and_exit_code
    with_fake([ok(lobby("exec/run"))]) do |fake|
      got = client(fake).exec("my-site", "uname -a")
      req = fake.seen.first
      assert_equal %w[POST /v1/computer/exec], [req.method, req.path]
      assert_equal({ "computer" => "my-site", "command" => "uname -a" }, req.json)
      refute req.headers.key?("idempotency-key")
      assert got.success?
      assert_equal Encoding::BINARY, got.output.encoding
      assert got.text.start_with?("Linux my-site ")
    end
  end

  def test_a_nonzero_exit_is_the_answer_with_its_output
    with_fake([ok({ "output" => ["no such file\n"].pack("m0"), "exit_code" => 2 })]) do |fake|
      got = client(fake).exec("my-site", "ls /nope")
      assert_equal [2, "no such file\n", false], [got.exit_code, got.text, got.success?]
    end
  end

  def test_a_silent_commands_null_output_is_empty_and_keeps_its_exit_code
    with_fake([ok({ "output" => nil, "exit_code" => 1 }), ok({ "output" => nil, "exit_code" => 0 })]) do |fake|
      c = client(fake)
      failed = c.exec("my-site", "false")
      assert_equal ["", 1], [failed.output, failed.exit_code]
      refute failed.success?
      assert c.exec("my-site", "true").success?
    end
  end

  def test_binary_output_is_kept_as_bytes
    bytes = "\x00\xff\xfe".b
    with_fake([ok({ "output" => [bytes].pack("m0"), "exit_code" => 0 })]) do |fake|
      assert_equal bytes, client(fake).exec("my-site", "head -c3 f").output
    end
  end

  def test_stdin_goes_in_the_body_or_as_the_body
    small = "hello\x00".b
    large = "x" * (Heaven::Client::EXEC_JSON_STDIN_LIMIT + 1)
    with_fake([ok(lobby("exec/run")), ok(lobby("exec/run"))]) do |fake|
      c = client(fake)
      c.exec("my-site", "cat", stdin: small)
      c.exec("my-site", "wc -c", stdin: large)
      assert_equal small, fake.seen[0].json["stdin"].unpack1("m0")
      assert_equal({ "computer" => ["my-site"], "command" => ["wc -c"] }, fake.seen[1].query)
      assert_equal "application/octet-stream", fake.seen[1].headers["content-type"]
      assert_equal large.bytesize, fake.seen[1].body.bytesize
    end
  end

  def test_a_lost_exec_is_unknown_and_never_sent_again
    with_fake([[200, FakeHeaven::DROP]]) do |fake|
      e = assert_raises(Heaven::UnknownOutcomeError) { client(fake).exec("my-site", "rm -rf /srv/old") }
      assert_nil e.request_id
      assert_includes e.message, "check before repeating"
      assert_equal 1, fake.seen.size
    end
  end

  def test_a_proxys_503_on_exec_is_unknown_and_never_sent_again
    with_fake([[503, "<html>upstream</html>"]]) do |fake|
      assert_raises(Heaven::UnknownOutcomeError) { client(fake).exec("my-site", "make deploy") }
      assert_equal 1, fake.seen.size
    end
  end

  def test_heavens_own_unavailable_on_exec_is_sent_again
    unreachable = refusal(503, kind: "unavailable", message: "The Computer could not be reached.")
    with_fake([unreachable, ok(lobby("exec/run"))]) do |fake|
      assert client(fake).exec("my-site", "uname -a").success?
      assert_equal 2, fake.seen.size
    end
  end

  def test_heavens_unknown_on_exec_is_raised_not_sent_again
    with_fake([refusal(503, kind: "unknown", message: "The outcome is unknown.")]) do |fake|
      assert_raises(Heaven::UnknownOutcomeError) { client(fake).exec("my-site", "make deploy") }
      assert_equal 1, fake.seen.size
    end
  end

  def test_an_exec_answer_later_than_the_timeout_is_unknown
    with_fake([[200, [:sleep, 1.0, ok(lobby("exec/run"))]]]) do |fake|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      e = assert_raises(Heaven::UnknownOutcomeError) { client(fake, timeout: 0.3).exec("my-site", "sleep 5") }
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.9
      assert_includes e.message, "No answer within 0.3 seconds"
      assert_equal 1, fake.seen.size
    end
  end
end

class OperationsTest < HeavenTest
  def accepted_op = lobby("computers/create")["operation"]

  def test_get_reads_without_waiting
    with_fake([ok(lobby("operations/read"))]) do |fake|
      op = client(fake).operations.get("1c6f3a9e-8d2b-4e75-a041-6b9c2e7d3f18")
      assert_equal({ "operation" => ["1c6f3a9e-8d2b-4e75-a041-6b9c2e7d3f18"] }, fake.seen.first.query)
      assert op.complete?
    end
  end

  def test_wait_asks_heaven_to_wait_and_answers_the_finished_operation
    done = { "operation" => accepted_op.merge("state" => "complete") }
    with_fake([ok(done)]) do |fake|
      op = client(fake).operations.wait(accepted_op["id"], timeout: 45)
      assert_equal({ "operation" => [accepted_op["id"]], "wait" => ["true"], "timeout" => ["45s"] },
                   fake.seen.first.query)
      assert op.complete?
    end
  end

  # The lobby answers a wait that ends before the operation does with 503
  # unknown naming the operation (internal/lobby/commands.go, operation
  # view). wait reads it once by ID and answers it, still accepted.
  def test_heavens_wait_timeout_is_reconciled_by_one_plain_read
    still = refusal(503, kind: "unknown", operation_id: accepted_op["id"],
                         message: "The operation is still in progress. Check again with `operation view #{accepted_op['id']}`.")
    with_fake([still, ok({ "operation" => accepted_op })]) do |fake|
      op = client(fake).operations.wait(accepted_op["id"], timeout: 1)
      assert_equal "accepted", op.state
      refute op.done?
      assert_equal 2, fake.seen.size
      assert_equal ["true"], fake.seen[0].query["wait"]
      assert_equal({ "operation" => [accepted_op["id"]] }, fake.seen[1].query)
      assert fake.seen.all? { _1.method == "GET" && _1.path == "/v1/operation/" }
      assert_empty @slept
    end
  end

  def test_a_wait_past_one_requests_limit_waits_again
    still = refusal(503, kind: "unknown", operation_id: accepted_op["id"], message: "Still in progress.")
    done = { "operation" => accepted_op.merge("state" => "complete") }
    with_fake([still, ok({ "operation" => accepted_op }), ok(done)]) do |fake|
      assert client(fake).operations.wait(accepted_op["id"], timeout: 1500).complete?
      assert_equal [["true"], nil, ["true"]], fake.seen.map { _1.query["wait"] }
      assert_equal [["600s"], nil, ["600s"]], fake.seen.map { _1.query["timeout"] }
    end
  end

  def test_a_group_wait_timeout_is_reconciled_too
    group = { "id" => "grp-1", "kind" => "pool snapshot create", "state" => "accepted",
              "operations" => [accepted_op], "created_at" => "2026-11-16T12:00:00Z" }
    # A group's timeout may name no operation.
    still = refusal(503, kind: "unknown", message: "The operation is still in progress.")
    with_fake([still, ok({ "operation" => group })]) do |fake|
      op = client(fake).operations.wait("grp-1", timeout: 1)
      assert_instance_of Heaven::OperationGroup, op
      assert_equal "accepted", op.state
      assert_equal 1, op.operations.size
      assert_equal [["true"], nil], fake.seen.map { _1.query["wait"] }
      assert_equal ["grp-1"], fake.seen[1].query["operation"]
    end
  end

  def test_an_unknown_naming_another_operation_is_raised
    other = refusal(503, kind: "unknown", operation_id: "someone-else", message: "The outcome is unknown.")
    with_fake([other]) do |fake|
      e = assert_raises(Heaven::UnknownOutcomeError) { client(fake).operations.wait(accepted_op["id"], timeout: 1) }
      assert_equal "someone-else", e.operation_id
      assert_equal 1, fake.seen.size
    end
  end

  def test_a_wait_whose_answer_is_lost_or_garbled_is_never_guessed
    with_fake([[200, FakeHeaven::DROP], [503, "not json"], [200, "{\"version\":1,"]]) do |fake|
      e = assert_raises(Heaven::UnavailableError) { client(fake).operations.wait(accepted_op["id"], timeout: 1) }
      assert_nil e.operation_id
      assert_equal 3, fake.seen.size
      assert fake.seen.all? { _1.query["wait"] == ["true"] }
    end
  end

  def test_create_and_wait_raises_a_structured_timeout
    created = lobby("computers/create")
    still = refusal(503, kind: "unknown", operation_id: created["operation"]["id"], message: "Still in progress.")
    with_fake([ok(created), still, ok({ "operation" => created["operation"] })]) do |fake|
      e = assert_raises(Heaven::WaitTimeoutError) { client(fake).computers.create_and_wait("my-site", timeout: 1) }
      assert_equal "accepted", e.operation.state
      assert_equal "create-my-site", e.request_id
      assert_equal 1, fake.seen.count { _1.method == "POST" }
    end
  end
end

class ErrorsTest < HeavenTest
  def test_each_kind_is_its_class_with_every_field
    pay = refusal(402, kind: "payment_required", message: "web needs payment.", url: "https://pay.example/1",
                       action: { command: "pool start", line: "pool start web" }, operation_id: "op-9")
    with_fake([pay]) do |fake|
      e = assert_raises(Heaven::PaymentRequiredError) { client(fake).computers.list }
      assert_equal "https://pay.example/1", e.url
      assert_equal Heaven::ErrorAction.new(command: "pool start", line: "pool start web"), e.action
      assert_equal "op-9", e.operation_id
      assert_equal "req-from-fake", e.heaven_request_id
      assert_equal "web needs payment.", e.body["message"]
      assert_kind_of Heaven::Error, e
    end
  end

  def test_a_kind_this_sdk_does_not_know_is_a_plain_error
    with_fake([refusal(418, kind: "teapot", message: "New kind.")]) do |fake|
      e = assert_raises(Heaven::Error) { client(fake).computers.list }
      assert_equal [Heaven::Error, "teapot"], [e.class, e.kind]
    end
  end

  def test_rate_limited_waits_retry_after_then_sends_again
    with_fake([refusal(429, kind: "rate_limited", message: "Slow down.", retry_after: 3),
               ok(lobby("computers/view"))]) do |fake|
      assert_equal 2, client(fake).computers.list.total
      assert_equal [3], @slept
    end
  end

  def test_a_retry_after_header_is_honored
    with_fake([refusal(429, { "Retry-After" => "4" }, kind: "busy", message: "Busy."), ok(lobby("computers/view"))]) do |fake|
      client(fake).computers.list
      assert_equal [4], @slept
    end
  end

  def test_a_retry_after_past_max_retry_wait_is_raised_at_once
    with_fake([refusal(429, kind: "rate_limited", message: "Slow down.", retry_after: 120)]) do |fake|
      e = assert_raises(Heaven::RateLimitedError) { client(fake).computers.list }
      assert_equal 120, e.retry_after
      assert_equal 1, fake.seen.size
    end
  end

  # Its retry_after paces the caller. Sending it again is theirs to decide,
  # with a request ID or without.
  def test_a_purchase_refused_for_no_room_is_never_sent_again
    [nil, "buy-1"].each do |request_id|
      with_fake([refusal(409, kind: "over_capacity", message: "No room right now.", retry_after: 30), ok({})]) do |fake|
        e = assert_raises(Heaven::OverCapacityError) do
          client(fake).request(:post, "/v1/organization/capacity/create", body: { plan: 4 }, request_id: request_id)
        end
        assert_equal 30, e.retry_after
        assert_equal 1, fake.seen.size
        assert_empty @slept
      end
    end
  end
end

class SafetyTest < HeavenTest
  def test_only_an_https_origin_or_a_loopback_http_one
    ["http://heaven.dev", "https://user:pw@heaven.dev", "https://heaven.dev/v1", "https://heaven.dev?x=1",
     "ftp://heaven.dev", "heaven.dev", "http://10.0.0.1:8080"].each do |bad|
      assert_raises(ArgumentError, bad) { Heaven::Client.new(api_key: KEY, base_url: bad) }
    end
    assert_equal "https://heaven-staging.dev", Heaven::Client.new(api_key: KEY, domain: "heaven-staging.dev").base_url
    assert_equal "http://[::1]:8080", Heaven::Client.new(api_key: KEY, base_url: "http://[::1]:8080").base_url
    assert_equal "http://localhost:9", Heaven::Client.new(api_key: KEY, base_url: "http://localhost:9/").base_url
  end

  def test_the_key_is_never_shown
    c = Heaven::Client.new(api_key: KEY)
    refute_includes c.inspect, KEY
    refute_includes c.to_s, KEY
  end

  def test_project_login
    saved = ENV.to_h
    Dir.mktmpdir do |dir|
      ENV.replace("XDG_CONFIG_HOME" => dir, "LOCALAPPDATA" => dir)
      assert_raises(ArgumentError) { Heaven::Client.new }
      root = File.join(dir, "heaven")
      FileUtils.mkdir_p(File.join(root, "sign-in"))
      File.write(File.join(root, "hvn-host"), "runtime.example\n")
      path = File.join(root, "sign-in/runtime.example.json")
      File.write(path, '{"id":"current","token":"hcli_fixture","expires_at":"2099-01-01T00:00:00Z"}')
      File.write("#{path}.project", '{"session":"current","project":"11111111-2222-4333-8444-555555555555"}')
      api = Heaven::Client.new
      seen = []
      api.define_singleton_method(:send_once) do |_, target, _, headers, _|
        seen << [target, headers["Authorization"]]
        Struct.new(:data).new({ "sandboxes" => [] })
      end
      assert_equal "https://runtime.example", api.base_url
      assert_empty api.sandboxes.list
      assert_equal [["/v1/sandboxes?project=11111111-2222-4333-8444-555555555555", "Bearer hcli_fixture"]], seen
      assert_raises(ArgumentError) { api.request(:get, "/v1/computer/") }
      ENV["HEAVEN_PROJECT_ID"] = "other"
      assert_match(/HEAVEN_PROJECT_ID/, assert_raises(ArgumentError) { Heaven::Client.new }.message)
      ENV.delete("HEAVEN_PROJECT_ID")
      File.write("#{path}.project", '{"session":"old","project":"11111111-2222-4333-8444-555555555555"}')
      assert_match(/project use/, assert_raises(ArgumentError) { Heaven::Client.new }.message)
      File.write(path, '{"id":"current","token":"hcli_fixture","expires_at":"2001-01-01T00:00:00Z"}')
      assert_match(/auth login/, assert_raises(ArgumentError) { Heaven::Client.new }.message)
      ENV["HEAVEN_DOMAIN"] = "other.example"
      assert_match(/HEAVEN_DOMAIN/, assert_raises(ArgumentError) { Heaven::Client.new }.message)
      ENV["HEAVEN_API_KEY"] = "explicit"
      assert_equal "https://other.example", Heaven::Client.new.base_url
    end
  ensure
    ENV.replace(saved)
  end

  def test_a_redirect_is_never_followed
    with_fake([[307, "", { "Location" => "https://elsewhere.example/v1/computer/create" }]]) do |fake|
      e = assert_raises(Heaven::RedirectError) { client(fake).computers.create("my-site") }
      assert_equal 307, e.status
      assert_includes e.message, "elsewhere.example"
      assert_equal 1, fake.seen.size
    end
  end

  def test_request_takes_only_a_path_on_the_origin
    with_fake do |fake|
      c = client(fake)
      ["https://evil.example/v1/", "//evil.example/v1/", "/v1/../x", "/v1/?a=b", "/v1/#f", "/v1\\x", "v1/",
       "/v1/@evil", "/v1/ x"].each do |bad|
        assert_raises(ArgumentError, bad) { c.request(:get, bad) }
      end
      assert_empty fake.seen
    end
  end

  def test_a_change_without_a_request_id_cannot_be_made_repeatable
    with_fake do |fake|
      assert_raises(ArgumentError) { client(fake).request(:post, "/v1/computer/exec", body: {}, retry_mode: :idempotent) }
      assert_empty fake.seen
    end
  end

  def test_a_connection_never_made_is_unavailable_and_says_nothing_was_sent
    port = TCPServer.open("127.0.0.1", 0) { _1.addr[1] } # closed again: nothing listens
    c = Heaven::Client.new(api_key: KEY, base_url: "http://127.0.0.1:#{port}", max_retries: 0)
    e = assert_raises(Heaven::UnavailableError) { c.exec("my-site", "uname") }
    assert_includes e.message, "Nothing was sent"
  end

  def test_a_stray_http_proxy_never_sees_a_loopback_request
    old = ENV.fetch("http_proxy", nil)
    ENV["http_proxy"] = "http://127.0.0.1:1"
    with_fake([ok(lobby("computers/view"))]) do |fake|
      assert_equal 2, client(fake).computers.list.total
    end
  ensure
    old ? ENV["http_proxy"] = old : ENV.delete("http_proxy")
  end
end

class CommandTest < HeavenTest
  def fake_with_catalog(*replies) = FakeHeaven.new([ok(catalog_answer), *replies])

  def test_command_sends_a_change_to_its_catalog_route_with_its_action
    fake = fake_with_catalog(ok({ "renamed" => true }))
    r = client(fake).command("pool rename", { pool: "web", name: "www" })
    assert_equal %w[GET /v1/command/], [fake.seen[0].method, fake.seen[0].path]
    req = fake.seen[1]
    assert_equal ["POST", ROUTES["pool rename"]["path"]], [req.method, req.path]
    assert_equal({ "pool" => "web", "name" => "www", "action" => "rename" }, req.json)
    refute req.headers.key?("idempotency-key")
    assert_equal({ "renamed" => true }, r.data)
    assert_equal "req-from-fake", r.heaven_request_id
  ensure
    fake.close
  end

  def test_a_command_that_takes_a_request_id_always_carries_one
    fake = fake_with_catalog(ok(lobby("computers/restart")), ok(lobby("computers/restart")))
    c = client(fake)
    c.command("restart", { computer: "my-site" })
    c.command("restart", { computer: "my-site" }, request_id: "restart-1")
    assert_match(/\A\h{8}-/, fake.seen[1].headers["idempotency-key"])
    assert_equal "restart-1", fake.seen[2].headers["idempotency-key"]
    assert_equal "restart", fake.seen[2].json["action"]
    assert_equal 1, fake.seen.count { _1.path == "/v1/command/" } # the catalog is read once
  ensure
    fake.close
  end

  def test_a_read_goes_in_the_query_with_its_view
    fake = fake_with_catalog(ok({ "ports" => [] }))
    client(fake).command("port view", { computer: "my-site" })
    req = fake.seen[1]
    assert_equal ["GET", ROUTES["port view"]["path"]], [req.method, req.path]
    assert_equal({ "computer" => ["my-site"], "view" => [ROUTES["port view"]["view"]] }, req.query)
  ensure
    fake.close
  end

  def test_command_refuses_before_sending_what_the_catalog_refuses
    fake = fake_with_catalog
    c = client(fake)
    assert_raises(ArgumentError) { c.command("pool rename", { pool: "web" }, request_id: "x") }
    assert_raises(ArgumentError) { c.command("restart", { request_id: "x" }) }
    assert_raises(ArgumentError) { c.command("no such command") }
    assert_raises(ArgumentError) { c.command("help") }
    assert_equal 1, fake.seen.size
  ensure
    fake.close
  end

  def test_an_alias_runs_its_command
    answer = catalog_answer
    answer["commands"].find { _1["name"] == "delete" }["aliases"] = ["rm"]
    fake = FakeHeaven.new([ok(answer), ok(lobby("computers/delete"))])
    client(fake).command("rm", { computers: ["my-site"] })
    assert_equal ROUTES["delete"]["path"], fake.seen[1].path
    assert fake.seen[1].headers.key?("idempotency-key")
  ensure
    fake.close
  end
end
