# frozen_string_literal: true

# Run only against an ephemeral project with test credit.
require "heaven"

api = Heaven::Client.new(base_url: ENV.fetch("HEAVEN_TEST_ORIGIN"), api_key: ENV.fetch("HEAVEN_API_KEY")).sandboxes
project = api.project
raise "wrong project selected" unless project.fetch("selected") == project.fetch("project").fetch("id")

memory = ENV["HEAVEN_TEST_MEMORY_SIZE"]
options = { size: memory, idempotency_key: "smoke-#{Heaven.new_idempotency_key}", stop_after_seconds: 60,
            labels: { test: "smoke" }, wait: false }
accepted = api.create(**options)
begin
  repeated = api.create(**options)
  raise "create retry changed the target" unless repeated.id == accepted.id && repeated.run == accepted.run

  accepted.wait
  box = api.get_run(accepted.run)
  raise "the run did not reach running" unless box.state == "running" && box.id == accepted.id
  raise "the name led to another sandbox" unless api.get(box.name).id == box.id
  raise "missing sandbox" unless api.list(state: "running", labels: { test: "smoke" }).any? { _1.id == box.id }

  file = "/var/tmp/heaven-sdk-smoke"
  bytes = "\x00\xffA".b
  raise "short upload" unless box.write_file(file, bytes) == bytes.bytesize
  raise "file differed after download" unless box.read_file(file) == bytes

  job = box.exec("printf smoke", wait: false)
  result = box.result(job.id).wait
  raise "command failed" unless result.exit_code.zero? && result.stdout == "smoke"
  raise "logs repeated what was read" unless box.logs(job.id, after: result.next).stdout.empty?
  raise "missing balance" unless api.wallet.key?("available_micros")

  # Every size keeps its files. A second stop changes nothing.
  2.times { raise "stop did not keep files" unless box.stop.state == "stopped" }
  raise "start did not run" unless box.start(stop_after_seconds: 60).state == "running"
  raise "file lost across stop" unless box.read_file(file) == bytes
  if memory
    timed = box.update(idle_timeout_seconds: 600, stop_after_seconds: 3600).status
    raise "update did not set the times" unless timed["idle_timeout_seconds"] == 600 && timed["stop_at"]

    timed = box.update(stop_after_seconds: 0).status
    raise "update changed the wrong time" if timed["idle_timeout_seconds"] != 600 || timed["stop_at"]
    raise "pause did not keep memory" unless box.pause.state == "paused"
    raise "resume did not run" unless box.resume(stop_after_seconds: 60).state == "running"
  end
ensure
  raise "delete left the sandbox" unless accepted.delete.state == "deleted"
end
