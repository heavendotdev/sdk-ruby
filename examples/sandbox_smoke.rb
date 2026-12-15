# frozen_string_literal: true

# Run only against an ephemeral project with test credit.
require "heaven"

api = Heaven::Client.new(base_url: ENV.fetch("HEAVEN_TEST_ORIGIN"), api_key: ENV.fetch("HEAVEN_API_KEY")).sandboxes
project = api.project
raise "wrong project selected" unless project.fetch("selected") == project.fetch("project").fetch("id")

size = ENV["HEAVEN_TEST_MEMORY_SIZE"]
options = { size: size, request_id: "smoke-#{Heaven.new_request_id}", seconds: 60, wait: false }
accepted = api.create(**options)
begin
  repeated = api.create(**options)
  raise "create retry changed the target" unless repeated.id == accepted.id && repeated.ticket == accepted.ticket

  box = api.ticket(accepted.ticket).wait
  raise "ticket did not reach running" unless box.phase == "running" && box.id == accepted.id
  raise "reconnect changed sandbox" unless api.connect(box.id).id == box.id
  raise "missing sandbox" unless api.list.any? { _1.id == box.id }

  file = "/var/tmp/heaven-sdk-smoke"
  bytes = "\x00\xffA".b
  raise "short upload" unless box.write_file(file, bytes) == bytes.bytesize
  raise "file differed after download" unless box.read_file(file) == bytes

  job = box.exec("printf smoke", wait: false)
  result = box.result(job.job).wait
  raise "command failed" unless result.exit_code.zero? && result.text == "smoke"

  logs = box.logs(job.job)
  raise "logs differed from result" unless logs["output"] == result.output && logs["next"] == 5
  raise "missing balance" unless api.wallet.key?("available")

  # Stop keeps files on the default size.
  raise "stop did not keep files" unless box.stop.persistence == "files"
  parked = api.connect(box.id)
  raise "stopped sandbox not saved" unless parked.phase == "suspended" && parked.persistence == "files"
  raise "start did not run" unless box.start(size: size, seconds: 60).phase == "running"
  raise "file lost across stop" unless box.read_file(file) == bytes
  if size
    raise "suspend did not keep memory" unless box.suspend.persistence == "memory"
    raise "resume did not run" unless box.resume(size: size, seconds: 60).phase == "running"
  end
ensure
  accepted.delete
end
