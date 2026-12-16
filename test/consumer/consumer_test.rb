# frozen_string_literal: true

# A program outside this repository using the installed heaven-sdk gem.
# script/check.sh copies this file and fake_heaven.rb into an empty
# directory and runs it with only the installed gem on the load path.
#
#   ruby consumer_test.rb EXAMPLE_PATH
require "minitest/autorun"
require "rbconfig"
require "heaven"
require_relative "fake_heaven"

EXAMPLE = ARGV.fetch(0)

# A lobby with one Computer, "keep-me", that existed before the example.
class Lobby
  attr_reader :fake, :deleted

  def initialize
    @computers = { "keep-me" => "id-keep-me" }
    @deleted = []
    @fake = FakeHeaven.new([], default: ->(req) { answer(req) })
  end

  def answer(req)
    case [req.method, req.path]
    when ["POST", "/v1/computer/create"]
      name = req.json["name"]
      if @computers.key?(name)
        return FakeHeaven.refusal(409, kind: "conflict", message: "The name #{name} is taken.")
      end

      @computers[name] = "id-#{name}"
      FakeHeaven.ok({ "operation" => op("op-#{name}", "id-#{name}", "accepted"),
                      "request_id" => req.headers["idempotency-key"], "name" => name,
                      "ssh_dest" => "#{name}@heaven.dev", "url" => "https://#{name}.heaven.dev" })
    when ["GET", "/v1/operation/"]
      id = req.query["operation"].first
      if id.start_with?("op-slow-")
        # Heaven's wait ran out (operation view --wait): 503 unknown naming it.
        if req.query["wait"]
          return FakeHeaven.refusal(503, kind: "unknown", operation_id: id, message: "The operation is still in progress.")
        end

        return FakeHeaven.ok({ "operation" => op(id, id.sub("op-", "id-"), "accepted") })
      end
      FakeHeaven.ok({ "operation" => op(id, id.sub("op-", "id-"), "complete") })
    when ["POST", "/v1/computer/exec"]
      cmd = req.json["command"]
      out = cmd.start_with?("uname") ? { "output" => ["Linux 6.8.0\n"].pack("m0"), "exit_code" => 0 } : { "output" => nil, "exit_code" => 1 }
      FakeHeaven.ok(out)
    when ["POST", "/v1/computer/delete"]
      if req.json["computers"].any? { _1.start_with?("id-stuck-") }
        return FakeHeaven.refusal(403, kind: "denied", message: "This key may not delete.")
      end

      @deleted.concat(req.json["computers"])
      FakeHeaven.ok({ "results" => req.json["computers"].map { |id| { "computer" => { "id" => id }, "operation" => op("op-del", id, "accepted") } },
                      "request_id" => req.headers["idempotency-key"] })
    else
      [404, { "version" => 1, "error" => { "kind" => "not_found", "message" => "No route." } }]
    end
  end

  def op(id, computer_id, state)
    { "id" => id, "kind" => "create", "computer_id" => computer_id, "revision" => 1, "state" => state,
      "created_at" => "2026-12-02T12:00:00Z" }
  end
end

class ConsumerTest < Minitest::Test
  def test_the_gem_is_the_installed_one
    spec = Gem.loaded_specs.fetch("heaven-sdk")
    assert_equal Heaven::VERSION, spec.version.to_s
    loaded = $LOADED_FEATURES.find { _1.end_with?("/heaven/client.rb") }
    assert loaded.start_with?(spec.full_gem_path), loaded
  end

  def test_create_wait_exec_through_the_public_api
    lobby = Lobby.new
    client = Heaven::Client.new(api_key: "heaven1-dummy", base_url: lobby.fake.url)
    accepted, op = client.computers.create_and_wait("box", pool: "web", request_id: "consumer-1")
    assert_equal ["consumer-1", "complete"], [accepted.request_id, op.state]
    run = client.exec("box", "test -e /nope")
    assert_equal ["", 1, false], [run.output, run.exit_code, run.success?]
    assert_raises(Heaven::ConflictError) { client.computers.create("keep-me") }
  ensure
    lobby.fake.close
  end

  def test_the_installed_quickstart_recovers_the_result_and_deletes_the_sandbox
    box = { sandbox: "s", ticket: "t", phase: "running" }
    job = { sandbox: "s", job: "j" }
    fake = FakeHeaven.new([[200, box], [202, job.merge(pending: true)],
                           [200, job.merge(exit_code: 0, output: ["Linux\n"].pack("m0"))],
                           [200, box.merge(phase: "closed", outcome: "destroyed")]])
    api = Heaven::Client.new(api_key: "project-test", base_url: fake.url)
    path = File.join(Gem.loaded_specs.fetch("heaven-sdk").full_gem_path, "examples/quickstart.rb")
    out, = capture_io { Heaven::Client.stub(:new, api) { load path } }
    assert_equal "Linux\n", out
    assert_equal "/v1/sandboxes/s/jobs/j", fake.seen[2].path
    assert_equal ["DELETE", "/v1/sandboxes/s"], [fake.seen.last.method, fake.seen.last.path]
  ensure
    fake.close
  end

  def test_the_example_deletes_only_the_computer_it_created
    lobby = Lobby.new
    out = run_example(lobby, "scratch-box")
    assert_includes out, "uname: Linux 6.8.0 (exit 0)"
    assert_includes out, "test -e: exit 1"
    assert_equal ["id-scratch-box"], lobby.deleted
  ensure
    lobby.fake.close
  end

  def test_the_example_leaves_a_name_already_taken_alone
    lobby = Lobby.new
    out = run_example(lobby, "keep-me", status: 1)
    assert_includes out, "conflict: The name keep-me is taken."
    assert_empty lobby.deleted
  ensure
    lobby.fake.close
  end

  def test_the_example_deletes_a_computer_still_being_created_at_its_deadline
    lobby = Lobby.new
    out = run_example(lobby, "slow-box", status: 1)
    assert_includes out, "slow-box was not ready within 10 minutes"
    assert_includes out, "Deleted slow-box"
    assert_equal ["id-slow-box"], lobby.deleted
  ensure
    lobby.fake.close
  end

  def test_the_example_says_when_its_delete_fails
    lobby = Lobby.new
    out = run_example(lobby, "stuck-box", status: 1)
    assert_includes out, "test -e: exit 1"
    assert_includes out, "stuck-box was not deleted (denied: This key may not delete.)"
    assert_includes out, "heaven delete stuck-box"
  ensure
    lobby.fake.close
  end

  def run_example(lobby, name, status: 0)
    env = { "HEAVEN_API_KEY" => "heaven1-dummy", "HEAVEN_BASE_URL" => lobby.fake.url }
    out = IO.popen(env, [RbConfig.ruby, EXAMPLE, name], err: %i[child out], &:read)
    assert_equal status, $?.exitstatus, out
    out
  end
end
