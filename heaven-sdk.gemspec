# frozen_string_literal: true

require_relative "lib/heaven/version"

Gem::Specification.new do |s|
  s.name = "heaven-sdk"
  s.version = Heaven::VERSION
  s.summary = "Fast, reliable, and cheap sandboxes for coding agents."
  s.description = "Run commands in a Heaven Linux sandbox from Ruby, read results by job ID " \
                  "and pause the sandbox to go on later."
  s.authors = ["Heaven"]
  s.email = "support@heaven.dev"
  s.license = "Apache-2.0"
  s.homepage = "https://heaven.dev"
  s.required_ruby_version = ">= 3.2"
  s.files = Dir["lib/**/*.rb"] + %w[README.md LICENSE NOTICE heaven-sdk.gemspec examples/quickstart.rb examples/reconnect.rb]
  s.require_paths = ["lib"]
  s.metadata["documentation_uri"] = "https://heaven.dev/docs/sdks#ruby"
  s.metadata["source_code_uri"] = "https://github.com/heavendotdev/sdk-ruby"
  s.metadata["allowed_push_host"] = "https://rubygems.org"
  s.metadata["rubygems_mfa_required"] = "true"
end
