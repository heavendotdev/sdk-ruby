# frozen_string_literal: true

require "tmpdir"
require_relative "test_helper"

# The examples that come with the gem, against a stand-in.
class ExamplesTest < HeavenTest
  # Run an example whose Heaven::Client.new gives +client+.
  def example(name, client)
    path = File.expand_path("../examples/#{name}.rb", __dir__)
    Heaven::Client.define_singleton_method(:new) { |**| client }
    load(path, true)
  ensure
    Heaven::Client.singleton_class.send(:remove_method, :new)
  end

  def test_the_quickstart_prints_the_output_and_deletes_its_sandbox
    client, fake = serve do |r|
      r.path.end_with?("/exec") ? job("finished", stdout: "Linux\n") : sandbox(r.method == "DELETE" ? "deleted" : "running")
    end
    assert_equal "Linux\n", capture_io { example("quickstart", client) }.first
    assert_equal "DELETE /v2/sandboxes/s", fake.lines.last[0, 22]
  end

  # A Heaven that makes one sandbox for each name and one command for each key,
  # whatever happens to the answers. The block gets each request after that,
  # and can answer it in another way.
  def heaven(result: "finished")
    @boxes = {}
    @commands = []
    serve do |r|
      name = r.path[%r{\A/v2/sandboxes/(reconnect-[^/]+)\z}, 1]
      answer = if r.line == "POST /v2/sandboxes" then sandbox("running", sandbox: @boxes[r.json["name"]] ||= "s#{@boxes.size}", name: r.json["name"])
               elsif name then @boxes[name] ? sandbox("running", sandbox: @boxes[name], name: name) : refusal(404, "not_found")
               elsif r.path.end_with?("/exec")
                 @commands |= [r.key]
                 job("running", sandbox: "s0", job: r.key)
               elsif r.path.end_with?("/logs")
                 case r.query["after"]
                 when nil then job("running", sandbox: "s0", stdout: "one\n", next: "4")
                 when "4" then job("finished", sandbox: "s0", stdout: "two\n", next: "8")
                 else job("finished", sandbox: "s0", next: "8")
                 end
               elsif r.path.include?("/jobs/") && !r.query["wait_seconds"] then job("running", sandbox: "s0", job: r.path.split("/").last)
               elsif r.path.include?("/jobs/") then job(result, sandbox: "s0", job: r.path.split("/").last, stdout: "one\ntwo\n", exit_code: result == "unknown" ? nil : 0)
               else sandbox(r.method == "DELETE" ? "deleted" : "running", sandbox: "s0")
               end
      (yield r if block_given?) || answer
    end
  end

  # Run the reconnect example. Returns what it printed, and how it ended.
  def reconnect(client)
    ended = nil
    out, err = capture_io do
      example("reconnect", client)
    rescue SystemExit, Interrupt => e
      ended = e.class
    end
    [out, err, ended]
  end

  def in_a_folder(&block) = Dir.mktmpdir { |dir| Dir.chdir(dir, &block) }

  def test_the_reconnect_example_keeps_the_sandbox_of_a_command_that_did_not_finish
    %w[cancelled unknown].each do |state|
      client, fake = heaven(result: state)
      in_a_folder do
        assert_equal ["one\ntwo\n", "The command is #{state}. Sandbox s0 is kept with its files.\n", SystemExit], reconnect(client)
        assert_empty Dir.children(".")
      end
      assert_empty fake.lines.grep(/DELETE/)
    end
  end

  def test_the_reconnect_example_stopped_at_any_request_starts_one_sandbox_and_one_command
    stopped = (1..).take_while do |number|
      count = 0
      program = Thread.current
      client, fake = heaven do
        # Heaven got the request, and the program ends before the answer.
        next if (count += 1) != number

        program.raise(Interrupt)
        :drop
      end
      in_a_folder do
        first, _, ended = reconnect(client)
        # Without the file, a new run is for a new command.
        second, = reconnect(client) if ended && !Dir.empty?(".")
        end_of_it = "The command ended with exit code 0. Deleting sandbox s0.\n"
        assert_equal "one\ntwo\n#{end_of_it}", "#{first}#{second}", "stopped at request #{number}"
        assert_empty Dir.children(".")
        assert_equal [1, 1], [@boxes.size, @commands.size], "stopped at request #{number}"
        # Stopped right before the delete, it has named the sandbox, which
        # also stops by itself within an hour.
        assert_equal number == 9 ? [] : ["s0"], fake.lines.grep(/DELETE/).map { _1[%r{sandboxes/(\w+)}, 1] }.uniq
        ended
      end
    end
    # The lookup, the create, the command, its result, three reads of its
    # output, its result again, and the two requests of the delete.
    assert_equal 10, stopped.size
  end

  def test_the_reconnect_example_goes_on_with_the_same_command_after_no_answer
    down = true
    client, fake = heaven { |r| refusal(503, "unavailable") if down && r.path.end_with?("/exec") }
    in_a_folder do
      out, err, ended = reconnect(client)
      id = JSON.parse(File.read("reconnect.json")).fetch("id")
      assert_equal ["", SystemExit], [out, ended]
      assert_match(/unavailable.*\nRun this again to go on\. To give up, delete reconnect\.json and sandbox reconnect-#{id}, if it is there\./, err)
      down = false
      assert_match(/\Aone\ntwo\nThe command ended/, reconnect(client).first)
      assert_equal [id], @commands
    end
    assert_equal 1, fake.lines.count("POST /v2/sandboxes")
  end

  def test_the_reconnect_example_goes_on_with_only_the_result_permission_and_names_what_it_leaves
    client, fake = heaven { |r| refusal(403, "permission_missing", permission: "status") unless r.path.include?("/jobs/") }
    in_a_folder do
      File.write("reconnect.json", JSON.generate(sandbox: "s0", job: "j", after: "4"))
      out, err, ended = reconnect(client)
      assert_equal ["two\nThe command ended with exit code 0. Deleting sandbox s0.\n", SystemExit], [out, ended]
      assert_match(/\nSandbox s0 may still be there, so delete it yourself\.\n\z/, err)
      assert_empty Dir.children(".")
    end
    assert_equal ["GET /v2/sandboxes/s0"], fake.lines.grep_v(%r{/jobs/})
  end
end
