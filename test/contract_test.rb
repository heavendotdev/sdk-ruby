# frozen_string_literal: true

require_relative "test_helper"

# Each typed method sends to its command's route in the catalog
# (tests/api_routes.json) and carries an Idempotency-Key exactly when the
# lobby takes one for it (internal/commandinput/request_id_commands.json).
# A change to either fails here.
class ContractTest < HeavenTest
  CALLS = {
    "view" => [->(c) { c.computers.list }, "computers/view"],
    "create" => [->(c) { c.computers.create("my-site") }, "computers/create"],
    "delete" => [->(c) { c.computers.delete("my-site") }, "computers/delete"],
    "exec" => [->(c) { c.exec("my-site", "uname -a") }, "exec/run"],
    "operation view" => [->(c) { c.operations.get("op-1") }, "operations/read"]
  }.freeze

  CALLS.each do |command, (call, answer)|
    define_method("test_#{command.tr(' ', '_')}_is_sent_as_the_catalog_routes_it") do
      with_fake([ok(lobby(answer))]) do |fake|
        call.call(client(fake))
        req = fake.seen.first
        route = ROUTES.fetch(command)
        assert_equal [route["method"], route["path"]], [req.method, req.path]
        assert_nil route["view"]
        assert_nil route["action"]
        assert_equal TAKES_ID.fetch(command, false), req.headers.key?("idempotency-key"), command
      end
    end
  end

  # Every kind in docs/COMMANDS.md's table, and payment_required (402),
  # which docs/API.md documents and the table leaves out, has its class.
  def test_every_documented_kind_has_its_class
    table = File.read(File.join(REPO, "docs/COMMANDS.md"))[/^\| Kind \| HTTP \| Meaning \|.*?\n\n/m]
    kinds = table.scan(/^\| `([a-z_]+)` \| (\d+) \|/)
    refute_empty kinds
    assert_includes File.read(File.join(REPO, "docs/API.md")), "`payment_required` (402)"
    kinds << %w[payment_required 402]
    kinds.each do |kind, status|
      cls = Heaven::KINDS.fetch(kind)
      with_fake([refusal(status.to_i, kind: kind, message: "x")]) do |fake|
        assert_raises(cls) { client(fake, max_retries: 0).computers.list }
      end
    end
    assert_equal kinds.map(&:first).sort, Heaven::KINDS.keys.sort
  end
end
