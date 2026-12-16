# frozen_string_literal: true

# Creates a Computer, waits for it, runs two commands in it and deletes it.
#
#   HEAVEN_API_KEY=heaven1... ruby examples/legacy_computers.rb NAME [POOL]
#
# It deletes only the Computer its own create made, by that Computer's ID:
# a NAME already taken is refused (conflict) and left alone. Creating a
# Computer uses your pool's capacity while it exists.
# HEAVEN_BASE_URL points it at another origin (the tests' stand-in).
require "heaven"

$stdout.sync = true # its lines and the errors' stay in order
name, pool = ARGV
abort "usage: ruby examples/legacy_computers.rb NAME [POOL]" unless name

client = Heaven::Client.new(base_url: ENV.fetch("HEAVEN_BASE_URL", nil))
request_id = Heaven.new_request_id # one ID for every attempt of this create
created = nil
begin
  begin
    created = client.computers.create(name, pool: pool, request_id: request_id)
  rescue Heaven::UnknownOutcomeError
    # The SDK already sent it again; once more with the same ID answers
    # the first create if it happened, and never makes a second.
    created = client.computers.create(name, pool: pool, request_id: request_id)
  end
  puts "Creating #{created.name} (#{created.ssh_dest})"

  op = client.operations.wait(created.operation, timeout: 600)
  abort "#{created.name} was not ready within 10 minutes (operation #{op.id})." unless op.done?
  abort "Creating #{created.name} #{op.state}: #{op.message}" unless op.complete?

  run = client.exec(created.name, "uname -sr")
  puts "uname: #{run.text.strip} (exit #{run.exit_code})"

  run = client.exec(created.name, "test -e /no/such/file")
  puts "test -e: exit #{run.exit_code}" # non-zero is an answer, not an error
rescue Heaven::Error => e
  warn "#{e.kind}: #{e.message}"
  warn "Run: #{e.action.line}" if e.action
  warn "Request ID: #{e.heaven_request_id}" if e.heaven_request_id
  warn "#{name} may have been created; it was not deleted." if created.nil? && e.is_a?(Heaven::UnknownOutcomeError)
  exit 1
ensure
  if created
    begin
      result = client.computers.delete(created.operation.computer_id)
      result.failed.each { warn "Not deleted: #{_1.error.message}" }
      puts "Deleted #{created.name}" if result.failed.empty?
    rescue Heaven::Error => e
      warn "#{created.name} was not deleted (#{e.kind}: #{e.message}). Delete it with `heaven delete #{created.name}`."
      exit 1
    end
  end
end
