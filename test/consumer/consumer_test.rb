# frozen_string_literal: true

require "heaven"
require_relative "fake_heaven"

fake = FakeHeaven.new([200, { sandboxes: [], next_cursor: nil }])
client = Heaven::Client.new(api_key: "test-only", base_url: fake.url)
raise "unexpected sandbox" unless client.sandboxes.list.empty?

fake.close
