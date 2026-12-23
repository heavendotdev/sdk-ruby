# frozen_string_literal: true

# Run hvn auth login once or set HEAVEN_API_KEY.
require "heaven"

Heaven::Client.new.sandboxes.with_sandbox(stop_after_seconds: 300) do |box|
  job = box.exec("uname -s")
  raise job.stderr unless job.exit_code.zero?

  print job.stdout
end
