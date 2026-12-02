# frozen_string_literal: true

require_relative "lib/heaven/version"

Gem::Specification.new do |s|
  s.name = "heaven-sdk"
  s.version = Heaven::VERSION
  s.summary = "A client for Heaven's /v1 HTTPS API: Computers, operations and exec."
  s.description = "Lists, reads, creates and deletes Heaven Computers, waits for operations, runs bounded " \
                  "commands in a Computer and sends any command in Heaven's catalog. Standard library only."
  s.authors = ["Heaven"]
  s.email = "support@heaven.dev"
  s.license = "Apache-2.0"
  s.homepage = "https://heaven.dev"
  s.required_ruby_version = ">= 3.2"
  s.files = Dir["lib/**/*.rb"] + %w[README.md LICENSE NOTICE heaven-sdk.gemspec examples/quickstart.rb]
  s.require_paths = ["lib"]
  s.metadata["documentation_uri"] = "https://heaven.dev/docs/sdks#ruby"
  s.metadata["source_code_uri"] = "https://github.com/heavendotdev/sdk-ruby"
  s.metadata["allowed_push_host"] = "https://rubygems.org"
  s.metadata["rubygems_mfa_required"] = "true"
end
