# frozen_string_literal: true

require_relative "test_helper"

# A fork's labels are the whole set it is given, or with copy_labels the
# original's as Heaven accepts the fork, changed by labels. Heaven copies
# them, so the request is the same every time it is sent.
class ForkLabelsTest < HeavenTest
  def posts(fake) = fake.seen.select { _1.method == "POST" }

  def test_labels_are_the_whole_set_and_copy_labels_goes_only_when_asked
    client, fake = serve { |r| r.method == "GET" ? sandbox("stopped") : sandbox("running", sandbox: "c") }
    box = client.sandboxes.get("s")
    box.fork
    box.fork(labels: {})
    box.fork(labels: { team: "web" })
    box.fork(copy_labels: false, labels: { run: "3" })
    box.fork(copy_labels: true)
    box.fork("changed", copy_labels: true, labels: { "run" => "2", "stage" => "", owner: "ci" })
    assert_equal [{ "source_run" => "r" },
                  # {} is a choice: no labels at all.
                  { "labels" => {}, "source_run" => "r" },
                  { "labels" => { "team" => "web" }, "source_run" => "r" },
                  { "labels" => { "run" => "3" }, "source_run" => "r" },
                  { "copy_labels" => true, "source_run" => "r" },
                  { "name" => "changed", "labels" => { "run" => "2", "stage" => "", "owner" => "ci" }, "copy_labels" => true,
                    "source_run" => "r" }], posts(fake).map(&:json)
  end

  def test_a_fork_whose_answer_was_lost_goes_again_as_it_was_and_gets_the_same_copy
    made = {}
    client, fake = serve do |r|
      next sandbox("stopped", labels: { "team" => "web" }) if r.path == "/v2/sandboxes/s"

      if r.method == "POST"
        first = made.empty?
        # Heaven copies the labels as it accepts the fork, once for each key.
        made[r.key] ||= { "team" => "web", "run" => "2" }
        next :drop if first

        next sandbox("queued", sandbox: "c", run: "rc", labels: made[r.key])
      end
      sandbox("running", sandbox: "c", run: "rc", labels: made.values.first)
    end
    box = client.sandboxes.get("s")
    copy = box.fork(copy_labels: true, labels: { run: "2" })
    sent = posts(fake)
    assert_equal [2, 1, 1], [sent.size, sent.map(&:key).uniq.size, sent.map(&:body).uniq.size]
    assert_equal({ "labels" => { "run" => "2" }, "copy_labels" => true, "source_run" => "r" }, sent[0].json)
    assert_equal ["c", "rc", { "team" => "web", "run" => "2" }], [copy.id, copy.run, copy.labels]
    assert_equal [1, []], [made.size, fake.lines.grep(/\ADELETE/)]

    # The same call again with the same key sends the same request.
    again = box.fork(copy_labels: true, labels: { run: "2" }, idempotency_key: sent[0].key)
    assert_equal [1, ["c", "rc", { "team" => "web", "run" => "2" }]], [posts(fake).map(&:body).uniq.size,
                                                                         [again.id, again.run, again.labels]]
  end

  def test_a_fork_that_got_no_answer_names_its_key_and_is_sent_again_byte_for_byte
    down = true
    client, fake = serve do |r|
      next sandbox("stopped") if r.path == "/v2/sandboxes/s"
      next :drop if down

      r.method == "POST" ? sandbox("queued", sandbox: "c") : sandbox("running", sandbox: "c", labels: { "run" => "2" })
    end
    box = client.sandboxes.get("s")
    error = assert_fails(code: "no_answer") { box.fork(copy_labels: true, labels: { run: "2", team: "" }) }
    down = false
    copy = box.fork(copy_labels: true, labels: { run: "2", team: "" }, idempotency_key: error.idempotency_key)
    sent = posts(fake)
    assert_operator sent.size, :>, 2
    assert_equal [[error.idempotency_key], 1], [sent.map(&:key).uniq, sent.map(&:body).uniq.size]
    assert_equal ["c", { "run" => "2" }], [copy.id, copy.labels]
    assert_empty fake.lines.grep(/\ADELETE/)
  end

  def test_copy_labels_without_the_status_permission_is_refused_once
    client, fake = serve do |r|
      r.method == "GET" ? sandbox("stopped") : refusal(403, "permission_missing", permission: "status")
    end
    assert_fails(code: "permission_missing", permission: "status", status: 403) do
      client.sandboxes.get("s").fork(copy_labels: true)
    end
    assert_equal ["GET /v2/sandboxes/s", "POST /v2/sandboxes/s/fork"], fake.lines
  end
end
