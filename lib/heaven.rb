# frozen_string_literal: true

require_relative "heaven/version"
require_relative "heaven/errors"
require_relative "heaven/models"
require_relative "heaven/client"
require_relative "heaven/sandboxes"
require_relative "heaven/files"
require_relative "heaven/stream"

# Heaven's Ruby SDK: a client for the /v1 HTTPS API. Start with
# Heaven::Client.new; see README.md.
module Heaven
  # A fresh request ID (Client.new_request_id).
  def self.new_request_id = Client.new_request_id
end
