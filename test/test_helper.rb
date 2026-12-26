# frozen_string_literal: true

require "minitest/autorun"

# HEAVEN_SDK_INSTALLED=1 tests the installed gem, not this checkout's lib.
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__)) unless ENV["HEAVEN_SDK_INSTALLED"] == "1"
require "heaven"
require_relative "fake_heaven"

# Time that only passes when the SDK waits.
module TestClock
  class << self
    attr_accessor :time

    def now = time

    def sleep(seconds)
      self.time += seconds
    end
  end
end
Heaven.send(:remove_const, :Clock)
Heaven::Clock = TestClock

class HeavenTest < Minitest::Test
  def setup
    TestClock.time = 1000.0
    @fakes = []
  end

  def teardown = @fakes.each(&:close)

  def refusal(...) = FakeHeaven.refusal(...)
  def sandbox(...) = FakeHeaven.sandbox(...)
  def job(...) = FakeHeaven.job(...)

  # A stand-in and a client of it.
  def serve(*script, max_retries: 5, &answer)
    fake = FakeHeaven.new(*script, &answer)
    @fakes << fake
    [Heaven::Client.new(api_key: "project-key", base_url: fake.url, max_retries: max_retries), fake]
  end

  def assert_fails(type = Heaven::Error, **expected)
    error = assert_raises(type) { yield }
    assert_equal(expected, expected.to_h { |name, _| [name, error.public_send(name)] })
    error
  end
end
