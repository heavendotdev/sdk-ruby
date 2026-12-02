# frozen_string_literal: true

# The SDK against FakeHeaven, a loopback stand-in for the lobby, with a
# dummy key. Its answers are the lobby's own, read from this repository:
# web/apps/docs/generated/responses.json (what the lobby answered for the
# docs, TestReferenceResponsesPostgres), and the catalog's routes and
# request-ID commands from tests/api_routes.json and
# internal/commandinput/request_id_commands.json. Nothing is copied, so
# nothing drifts.
require "json"
require "minitest/autorun"

# HEAVEN_SDK_INSTALLED=1 tests the installed gem, not this checkout's lib.
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__)) unless ENV["HEAVEN_SDK_INSTALLED"] == "1"
require "heaven"
require_relative "fake_heaven"

REPO = File.expand_path("../../..", __dir__)
LOBBY = JSON.parse(File.read(File.join(REPO, "web/apps/docs/generated/responses.json")))
ROUTES = JSON.parse(File.read(File.join(REPO, "tests/api_routes.json")))
TAKES_ID = JSON.parse(File.read(File.join(REPO, "internal/commandinput/request_id_commands.json")))

# A recorded answer's data, deep-copied so a test may change it.
def lobby(key) = JSON.parse(JSON.generate(LOBBY.fetch(key).fetch("data")))

# The catalog GET /v1/command/ answers, built from the real routes: each
# command's route, and a request-id flag on those that take one.
def catalog_answer
  commands = ROUTES.map do |name, route|
    flags = TAKES_ID[name] ? [{ "name" => "request-id", "api" => "request_id", "type" => "string" }] : []
    { "name" => name, "route" => route, "flags" => flags, "retry" => TAKES_ID[name] ? "request-id" : "read" }
  end
  commands << { "name" => "help", "flags" => [], "retry" => "read" } # SSH only: no route
  { "commands" => commands }
end

class HeavenTest < Minitest::Test
  KEY = "heaven1-test-key"

  def ok(...) = FakeHeaven.ok(...)
  def refusal(...) = FakeHeaven.refusal(...)

  # A client of +fake+ that records its retry waits instead of sleeping.
  def client(fake, **kw)
    c = Heaven::Client.new(api_key: KEY, base_url: fake.url, **kw)
    @slept = []
    c.instance_variable_set(:@sleeper, ->(s) { @slept << s })
    c
  end

  def with_fake(script = [], **kw, &)
    FakeHeaven.open(script, **kw, &)
  end
end
