# frozen_string_literal: true

# Run hvn auth login once or set HEAVEN_API_KEY.
require "heaven"

api = Heaven::Client.new.sandboxes
api.with_sandbox(seconds: 60) do |box|
  job = box.exec("uname -s", wait: false)
  result = box.result(job.job).wait
  raise result.text unless result.exit_code.zero?
  print result.text
end
