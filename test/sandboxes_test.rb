# frozen_string_literal: true

require_relative "test_helper"

class SandboxesTest < HeavenTest
  RUNNING = { sandbox: "s", ticket: "t", pending: false, phase: "running" }.freeze
  QUEUED = RUNNING.merge(pending: true, phase: "queued").freeze
  CLOSED = RUNNING.merge(phase: "closed", outcome: "destroyed").freeze
  CANCELLED = RUNNING.merge(phase: "closed", outcome: "cancelled").freeze
  STOPPED = RUNNING.merge(phase: "closed", outcome: "suspended", persistence: "files").freeze
  SUSPENDED = STOPPED.merge(persistence: "memory").freeze

  def sent(req) = [req.method, req.path]

  def test_reconnect_timeout_and_cancel
    with_fake([[202, QUEUED], [200, QUEUED], [200, CANCELLED],
               [403, { error: "wrong project", code: "forbidden" }], [200, CLOSED]]) do |fake|
      api = client(fake).sandboxes
      error = assert_raises(Heaven::SandboxTimeout) { api.create("demo", timeout: 0, nested: true, template: "a" * 64, template_digest: "b" * 64) }
      first = fake.seen.first
      assert_equal %w[POST /v1/sandboxes], sent(first)
      assert_equal({ "name" => "demo", "nested" => true, "template" => "a" * 64, "template_digest" => "b" * 64 }, first.json)
      assert first.headers["idempotency-key"]
      assert_equal "Bearer #{KEY}", first.headers["authorization"]
      box = api.ticket(error.handle.ticket)
      assert_equal %w[GET /v1/sandbox-tickets/t], sent(fake.seen[1])
      assert_equal "cancelled", box.cancel.status["outcome"]
      assert_equal %w[POST /v1/sandbox-tickets/t/cancel], sent(fake.seen[2])
      assert_equal({}, fake.seen[2].json)
      assert fake.seen[2].headers["idempotency-key"]
      assert_raises(Heaven::DeniedError) { api.connect("other") }
      assert_equal %w[GET /v1/sandboxes/other], sent(fake.seen[3])
      failed = assert_raises(Heaven::SandboxFailed) { api.create }
      assert_equal ["t", "destroyed"], [failed.operation_id, failed.handle.status["outcome"]]
    end
  end

  def test_cancel_ends_a_detached_create
    with_fake([[202, QUEUED], [200, CANCELLED], [200, CANCELLED]]) do |fake|
      accepted = client(fake).sandboxes.create("demo", wait: false)
      assert accepted.pending
      assert_equal "cancelled", accepted.cancel(request_id: "c-1").status["outcome"]
      cancel = fake.seen[1]
      assert_equal ["POST", "/v1/sandbox-tickets/t/cancel", {}, "c-1"],
                   [cancel.method, cancel.path, cancel.json, cancel.headers["idempotency-key"]]
      failed = assert_raises(Heaven::SandboxFailed) { accepted.wait }
      assert_equal ["t", "cancelled"], [failed.operation_id, failed.handle.status["outcome"]]
      assert_equal %w[POST POST GET], fake.seen.map(&:method)
    end
  end

  def test_concurrent_execution_files_logs_previews_and_cleanup
    with_fake([[202, QUEUED], [200, RUNNING], [200, FakeHeaven::DROP], [202, { job: "j", pending: true }],
               [200, { job: "j", exit_code: 7, output: "b2sK" }], [200, { output: "/w==", next: 2 }],
               [200, { bytes: 1 }], [200, "\xff".b], [200, { name: "demo", revision: 1 }],
               [200, { withdrawn: true }], [202, CLOSED]]) do |fake|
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
      exec = fake.seen[2]
      assert_equal %w[POST /v1/sandboxes/s/exec], sent(exec)
      assert_equal({ "command" => "cmd", "job" => "j" }, exec.json)
      assert_equal %w[j j], fake.seen[2..3].map { _1.headers["idempotency-key"] }
      assert_equal sent(exec) + [exec.json], sent(fake.seen[3]) + [fake.seen[3].json]
      assert_equal %w[GET /v1/sandboxes/s/jobs/j], sent(fake.seen[4])
      assert_equal %w[GET /v1/sandboxes/s/jobs/j/logs], sent(fake.seen[5])
      assert_equal ["1"], fake.seen[5].query["offset"]
      upload = fake.seen[6]
      assert_equal ["POST", "/v1/sandboxes/s/files", ["/a b"], "application/octet-stream", "\xff".b],
                   [upload.method, upload.path, upload.query["path"], upload.headers["content-type"], upload.body]
      assert_equal ["GET", "/v1/sandboxes/s/files", ["/a b"]], sent(fake.seen[7]) + [fake.seen[7].query["path"]]
      assert_equal ["/v1/sandboxes/s/previews", { "port" => 3000, "visibility" => "private" }],
                   [fake.seen[8].path, fake.seen[8].json]
      assert_equal ["/v1/sandboxes/s/previews/withdraw", { "name" => "demo", "revision" => 1 }],
                   [fake.seen[9].path, fake.seen[9].json]
      cleanup = fake.seen.last
      assert_equal ["DELETE", "/v1/sandboxes/s", ""], sent(cleanup) + [cleanup.body]
      refute cleanup.headers.key?("content-type")
      assert cleanup.headers["idempotency-key"]
    end
  end

  def test_binary_transfer_uses_strict_base64
    with_fake([[200, RUNNING], [200, { data: "/wA=" }], [200, { data: "invalid!" }]]) do |fake|
      box = client(fake).sandboxes.connect("s")
      bytes = "\xff\x00".b
      assert_equal bytes, box.transfer("chunk", data: bytes)["data"]
      assert_equal "/wA=", fake.seen[1].json["data"]
      assert_raises(ArgumentError) { box.transfer("chunk") }
    end
  end

  def test_project_wallet_storage_and_automatic_job_id
    storage = { storage: { save: "save", quote: "price", maximum: 20 } }
    with_fake([[200, { selected: "p" }], [200, { available: 5 }], [200, RUNNING], [200, storage], [200, storage],
               [200, storage], [200, FakeHeaven::DROP], [202, { job: "j", pending: true }]]) do |fake|
      api = client(fake).sandboxes
      assert_equal "p", api.project["selected"]
      assert_equal 5, api.wallet["available"]
      box = api.connect("s")
      assert_equal "save", box.storage(save: "save")["storage"]["save"]
      price = box.quote(90)["storage"]
      assert_equal 20, price["maximum"]
      box.extend_storage(price["quote"], request_id: "extend-1")
      box.exec("true", wait: false)
      assert_equal %w[/v1/project/ /v1/project/wallet /v1/sandboxes/s /v1/sandboxes/s/storage
                      /v1/sandboxes/s/storage/quote /v1/sandboxes/s/storage/extend], fake.seen[0..5].map(&:path)
      assert_equal ["save"], fake.seen[3].query["save"]
      assert_equal({ "seconds" => 90 }, fake.seen[4].json)
      assert_equal({ "quote" => "price" }, fake.seen[5].json)
      assert_equal "extend-1", fake.seen[5].headers["idempotency-key"]
      assert_equal fake.seen[6].json, fake.seen[7].json
      fake.seen[6..].each { |r| assert_equal r.headers["idempotency-key"], r.json["job"] }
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
      assert_equal [%w[POST /v1/sandboxes], %w[GET /v1/sandbox-tickets/t], %w[GET /v1/sandbox-tickets/t],
                    %w[POST /v1/sandboxes/s/exec], %w[GET /v1/sandboxes/s/jobs/j], %w[GET /v1/sandboxes/s/jobs/j],
                    %w[GET /v1/sandboxes]], fake.seen.map { sent(_1) }
    end
  end

  def test_named_disk_snapshot
    saved = { snapshots: [{ snapshot: "base", phase: "ready" }] }
    removed = { snapshots: [{ snapshot: "base", phase: "deleted" }] }
    with_fake([[200, STOPPED], [200, saved], [200, saved], [200, RUNNING], [200, removed]]) do |fake|
      api = client(fake).sandboxes
      assert_equal "base", api.connect("s").snapshot("base").fetch("snapshot")
      assert_equal "ready", api.snapshots.first.fetch("phase")
      api.create(snapshot: "base")
      assert_equal "deleted", api.delete_snapshot("base").fetch("phase")
      assert_equal({ "snapshot" => "base", "source_ticket" => "t" }, fake.seen[1].json)
      assert_equal({ "snapshot" => "base" }, fake.seen[3].json)
      assert_equal %w[DELETE /v1/snapshots/base], sent(fake.seen.last)
    end
  end

  def test_fork_pins_the_stopped_ticket
    with_fake([[200, STOPPED], [200, RUNNING.merge(sandbox: "copy", ticket: "u")]]) do |fake|
      source = client(fake).sandboxes.connect("s")
      assert_equal "copy", source.fork(name: "child", request_id: "op").id
      assert_equal "s", source.id
      assert_equal %w[POST /v1/sandboxes/s/fork], sent(fake.seen.last)
      assert_equal({ "name" => "child", "source_ticket" => "t" }, fake.seen.last.json)
    end
  end

  def test_lifecycle_routes_bodies_and_persistence
    parked = { sandbox: "s", phase: "suspended", persistence: "memory" }
    with_fake([[200, parked], [202, STOPPED], [202, RUNNING], [202, SUSPENDED], [202, RUNNING],
               [202, CLOSED], [202, CLOSED]]) do |fake|
      box = client(fake).sandboxes.connect("s")
      assert_equal %w[suspended memory], [box.phase, box.persistence]
      assert_equal "files", box.stop.persistence
      assert_equal "running", box.start(seconds: 120).phase
      assert_equal "memory", box.suspend.persistence
      assert_equal "running", box.resume(size: "small", seconds: 60).phase
      assert_equal "destroyed", box.delete(request_id: "del-1").status["outcome"]
      assert_equal "destroyed", box.destroy.status["outcome"]
      changes = fake.seen[1..]
      assert_equal [%w[POST /v1/sandboxes/s/stop], %w[POST /v1/sandboxes/s/start], %w[POST /v1/sandboxes/s/suspend],
                    %w[POST /v1/sandboxes/s/resume], %w[DELETE /v1/sandboxes/s], %w[DELETE /v1/sandboxes/s]],
                   changes.map { sent(_1) }
      assert_equal [{}, { "seconds" => 120 }, {}, { "size" => "small", "seconds" => 60 }, nil, nil],
                   changes.map(&:json)
      assert_equal "del-1", changes[4].headers["idempotency-key"]
      assert_equal 6, changes.map { _1.headers["idempotency-key"] }.compact.uniq.size
    end
  end

  def test_lost_answers_repeat_the_same_change_and_waits_only_read
    with_fake([[200, RUNNING], [200, FakeHeaven::DROP], [202, QUEUED], [200, SUSPENDED],
               [200, FakeHeaven::DROP], [202, CLOSED]]) do |fake|
      box = client(fake).sandboxes.connect("s")
      assert_equal "memory", box.suspend(request_id: "sus-1").persistence
      box.delete(request_id: "del-1")
      shape = ->(req) { sent(req) + [req.headers["idempotency-key"], req.body] }
      assert_equal [["POST", "/v1/sandboxes/s/suspend", "sus-1", "{}"]] * 2, fake.seen[1..2].map(&shape)
      assert_equal %w[GET /v1/sandbox-tickets/t], sent(fake.seen[3])
      assert_equal [["DELETE", "/v1/sandboxes/s", "del-1", ""]] * 2, fake.seen[4..5].map(&shape)
      assert_equal 6, fake.seen.size
    end
  end

  def test_stop_and_suspend_fail_without_their_persistence
    with_fake([[200, RUNNING], [202, QUEUED], [200, SUSPENDED], [202, SUSPENDED.except(:persistence)],
               [202, STOPPED]]) do |fake|
      box = client(fake).sandboxes.connect("s")
      stop = assert_raises(Heaven::SandboxFailed) { box.stop }
      assert_equal ["sandbox_failed", "t", "t", "memory"],
                   [stop.kind, stop.operation_id, stop.handle.ticket, stop.handle.persistence]
      assert_includes stop.message, "persistence files"
      assert_equal "suspended", stop.body["outcome"]
      missing = assert_raises(Heaven::SandboxFailed) { box.suspend }
      assert_nil missing.handle.persistence
      assert_includes missing.message, "persistence missing"
      on_disk = assert_raises(Heaven::SandboxFailed) { box.suspend }
      assert_equal "files", on_disk.handle.persistence
      assert_equal %w[GET POST GET POST POST], fake.seen.map(&:method)
    end
  end

  def test_start_and_delete_require_their_end_and_refusals_raise_as_before
    conflict = [409, { error: "sandbox is running", code: "conflict" }]
    with_fake([[200, RUNNING], [202, CANCELLED], [202, STOPPED], conflict]) do |fake|
      box = client(fake).sandboxes.connect("s")
      start = assert_raises(Heaven::SandboxFailed) { box.start }
      assert_includes start.message, "phase closed"
      deleted = assert_raises(Heaven::SandboxFailed) { box.delete }
      assert_equal "suspended", deleted.handle.status["outcome"]
      refused = assert_raises(Heaven::ConflictError) { box.stop }
      assert_equal 409, refused.status
      assert_equal 4, fake.seen.size
    end
  end

  def test_detached_changes_and_timeouts_keep_their_expected_end
    with_fake([[200, RUNNING], [202, QUEUED], [200, STOPPED], [202, QUEUED], [200, QUEUED], [200, STOPPED],
               [202, QUEUED], [202, QUEUED]]) do |fake|
      box = client(fake).sandboxes.connect("s")
      handle = box.stop(wait: false)
      assert handle.pending
      assert_equal 2, fake.seen.size
      assert_equal "files", handle.wait.persistence
      late = assert_raises(Heaven::SandboxTimeout) { box.suspend(timeout: 0) }
      failed = assert_raises(Heaven::SandboxFailed) { late.handle.wait }
      assert_equal "files", failed.handle.persistence
      assert box.start(wait: false).pending
      assert box.delete(wait: false).pending
      assert_equal %w[GET POST GET POST GET GET POST DELETE], fake.seen.map(&:method)
    end
  end

  def test_path_segments_are_checked_before_sending
    with_fake([[200, RUNNING]]) do |fake|
      api = client(fake).sandboxes
      ["", "../s", "a/b", "s?x=1", "s#f", "https://evil.example", "%2e%2e", "s\n", "a" * 65, "é", nil, 7].each do |bad|
        assert_raises(ArgumentError, bad.inspect) { api.connect(bad) }
        assert_raises(ArgumentError, bad.inspect) { api.ticket(bad) }
      end
      longest = "Ab_9-#{'x' * 59}"
      box = api.connect(longest)
      assert_equal "/v1/sandboxes/#{longest}", fake.seen.first.path
      %w[../j j/logs].each do |bad|
        assert_raises(ArgumentError) { box.result(bad) }
        assert_raises(ArgumentError) { box.logs(bad) }
      end
      assert_raises(ArgumentError) { box.exec("true", request_id: "has.dot") }
      stray = Heaven::Sandbox.new(api, { "sandbox" => "../x", "ticket" => "t/../u", "phase" => "running" })
      assert_raises(ArgumentError) { stray.delete }
      assert_raises(ArgumentError) { stray.stop }
      assert_raises(ArgumentError) { stray.cancel }
      assert_equal 1, fake.seen.size
    end
  end
end
