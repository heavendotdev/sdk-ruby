# frozen_string_literal: true

require_relative "test_helper"

class SandboxesTest < HeavenTest
  RUNNING = { sandbox: "s", ticket: "t", pending: false, phase: "running" }.freeze
  QUEUED = RUNNING.merge(pending: true, phase: "queued").freeze
  CLOSED = RUNNING.merge(phase: "closed", outcome: "destroyed").freeze

  def test_reconnect_timeout_and_cancel
    with_fake([[202, QUEUED], [200, QUEUED], [200, CLOSED],
               [403, { error: "wrong project", code: "forbidden" }], [200, CLOSED]]) do |fake|
      api = client(fake).sandboxes
      error = assert_raises(Heaven::SandboxTimeout) { api.create("demo", timeout: 0) }
      assert_equal "/v1/sandbox/create", fake.seen.first.path
      assert_equal "Bearer #{KEY}", fake.seen.first.headers["authorization"]
      box = api.ticket(error.handle.ticket)
      assert_equal ["t"], fake.seen[1].query["ticket"]
      box.cancel
      assert_equal({ "action" => "cancel", "ticket" => "t" }, fake.seen[2].json)
      assert_raises(Heaven::DeniedError) { api.connect("other") }
      assert_raises(Heaven::Error) { api.create }
    end
  end

  def test_concurrent_execution_files_logs_previews_and_cleanup
    with_fake([[202, QUEUED], [200, RUNNING], [200, FakeHeaven::DROP], [202, { job: "j", pending: true }],
               [200, { job: "j", exit_code: 7, output: "b2sK" }], [200, { output: "/w==", next: 2 }],
               [200, { bytes: 1 }], [200, "\xff".b], [200, { name: "demo", revision: 1 }],
               [200, { withdrawn: true }], [200, CLOSED]]) do |fake|
      assert_raises(ArgumentError) do
        client(fake).sandboxes.with_sandbox do |box|
          job = Thread.new { box.exec("cmd", wait: false, request_id: "j") }.value
          result = box.result(job.job)
          assert_equal "ok\n", result.text
          assert_equal 7, result.exit_code
          assert_equal "\xff".b, box.logs(job.job, offset: 1)["output"]
          assert_equal 1, box.write_file("/a b", "\xff".b)
          assert_equal "\xff".b, box.read_file("/a b")
          preview = box.preview(3000)
          assert box.withdraw(preview["name"], preview["revision"])
          raise ArgumentError, "callback"
        end
      end
      assert_equal %w[j j], fake.seen[2..3].map { _1.headers["idempotency-key"] }
      assert_equal fake.seen[2].json, fake.seen[3].json
      assert_equal ["1"], fake.seen[5].query["offset"]
      assert_equal "\xff".b, fake.seen[6].body
      assert_equal ["/a b"], fake.seen[7].query["path"]
      assert_equal "private", fake.seen[8].json["visibility"]
      assert_equal "/v1/sandbox/delete", fake.seen.last.path
    end
  end

  def test_project_storage_and_automatic_job_id
    storage = { storage: { save: "save", quote: "price", maximum: 20 } }
    with_fake([[200, { selected: "p" }], [200, RUNNING], [200, storage], [200, storage], [200, storage],
               [200, FakeHeaven::DROP], [202, { job: "j", pending: true }]]) do |fake|
      api = client(fake).sandboxes
      assert_equal "p", api.project["selected"]
      box = api.connect("s")
      assert_equal "save", box.storage(save: "save")["storage"]["save"]
      price = box.quote(90)["storage"]
      assert_equal 20, price["maximum"]
      box.extend_storage(price["quote"], request_id: "extend-1")
      box.exec("true", wait: false)
      assert_equal ["save"], fake.seen[2].query["save"]
      assert_equal({ "sandbox" => "s", "seconds" => 90 }, fake.seen[3].json)
      assert_equal({ "sandbox" => "s", "quote" => "price" }, fake.seen[4].json)
      assert_equal "extend-1", fake.seen[4].headers["idempotency-key"]
      assert_equal fake.seen[5].json, fake.seen[6].json
      fake.seen[5..].each { |r| assert_equal r.headers["idempotency-key"], r.json["job"] }
    end
  end

  def test_poll_errors_keep_accepted_ids_and_list_exposes_creation_time
    denied = [403, { error: "cannot poll", code: "forbidden" }]
    created = "2026-12-13T10:01:00Z"
    with_fake([[202, QUEUED], denied, [200, RUNNING], [202, { job: "j", pending: true }], denied,
               [200, { job: "j", exit_code: 7 }], [200, { sandboxes: [RUNNING.merge(created_at: created)] }]]) do |fake|
      api = client(fake).sandboxes
      start = assert_raises(Heaven::DeniedError) { api.create }
      assert_equal "t", start.operation_id
      assert_equal 403, start.status
      box = api.ticket(start.operation_id)
      assert_nil box.created_at
      command = assert_raises(Heaven::DeniedError) { box.exec("cmd") }
      assert_equal "j", command.operation_id
      assert_equal 7, box.result(command.operation_id).exit_code
      assert_equal created, api.list.first.created_at
      assert_equal %w[POST GET GET POST GET GET GET], fake.seen.map(&:method)
    end
  end
end
