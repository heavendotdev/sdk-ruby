# frozen_string_literal: true

# Start a long command, stop this program at any time with Ctrl-C, and run it
# again to go on. The command runs once, and its output goes on where it was.
#
# Run hvn auth login once or set HEAVEN_API_KEY.
require "heaven"
require "json"

saved = "reconnect.json"
save = lambda do |state|
  File.write("#{saved}.new", JSON.generate(state))
  File.rename("#{saved}.new", saved) # So the file is always whole.
end

api = Heaven::Client.new.sandboxes
# This ID is saved before it is used. A run after one that stopped halfway
# finds the same sandbox by its name, and the same command by its key.
save.call(id: Heaven.new_idempotency_key) unless File.exist?(saved)
state = JSON.parse(File.read(saved))
if (id = state["id"])
  begin
    box, = api.get_or_create("reconnect-#{id}", stop_after_seconds: 3600)
    job = box.wait.exec("for i in {1..60}; do echo line $i; sleep 1; done", wait: false, idempotency_key: id)
    save.call(state = job.reference)
  rescue Heaven::Error => e
    abort "#{e.message}\nRun this again to go on. To give up, delete #{saved} and sandbox reconnect-#{id}, if it is there."
  end
end

job = api.reconnect(state) # From here on a key needs only the result permission.
$stdout.binmode
job.stream do |chunk|
  warn "Some output is missing here." if chunk.truncated
  # Raw bytes, because the next run can begin in the middle of a character.
  $stdout.write(chunk.stdout_raw)
  $stdout.flush
  save.call(job.reference(after: chunk.next)) # Only now has this output been used.
end
done = begin
  job.wait
rescue Heaven::SandboxFailed => e
  e.handle # It has no exit code.
end
File.delete(saved)
# A cancelled command can have an exit code, too.
abort "The command is #{done.state}. Sandbox #{job.sandbox_id} is kept with its files." unless done.state == "finished"

puts "The command ended with exit code #{done.exit_code}. Deleting sandbox #{job.sandbox_id}."
begin
  api.get(job.sandbox_id).delete
rescue Heaven::Error => e
  abort "#{e.message}\nSandbox #{job.sandbox_id} may still be there, so delete it yourself."
end
