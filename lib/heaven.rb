# frozen_string_literal: true

require_relative "heaven/version"
require_relative "heaven/errors"
require_relative "heaven/client"
require_relative "heaven/sandboxes"

# Run code in Heaven Linux sandboxes for coding agents.
# Start with Heaven::Client.new.sandboxes and a CLI sign-in or project key.
module Heaven
  # A new key for a change (Client.new_idempotency_key).
  def self.new_idempotency_key = Client.new_idempotency_key
end
