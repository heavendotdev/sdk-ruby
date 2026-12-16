# frozen_string_literal: true

require_relative "heaven/version"
require_relative "heaven/errors"
require_relative "heaven/models"
require_relative "heaven/client"
require_relative "heaven/sandboxes"
require_relative "heaven/files"
require_relative "heaven/stream"

# Run code in Heaven Linux sandboxes for coding agents.
# Start with Heaven::Client.new.sandboxes and a CLI sign-in or project key.
module Heaven
  # A fresh request ID (Client.new_request_id).
  def self.new_request_id = Client.new_request_id
end
