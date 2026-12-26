# frozen_string_literal: true

require_relative "test_helper"

# What the SDK sends again, and what it does not.
class ClientTest < HeavenTest
  def test_passing_trouble_is_sent_again_five_times_with_the_same_key
    { "a busy sandbox" => [refusal(409, "sandbox_busy", retry_after_seconds: 1), 1],
      "a restart" => [refusal(503, "unavailable", retry_after_seconds: 2), 2],
      "too many starts" => [refusal(429, "too_many_starts", retry_after_seconds: 60, limit: 60), 60],
      "a proxy without Heaven" => [[502, "<html>Bad gateway</html>"], 0],
      "a lost connection" => [:drop, 0],
      "an answer that was cut short" => [[200, '{"sandbox":"s"'], 0] }.each do |name, (reply, asked)|
      failures = 5
      fake = nil
      client, fake = serve { fake.seen.size <= failures ? reply : sandbox("running") }
      assert_equal "running", client.sandboxes.create("web").state, name
      assert_equal 6, fake.seen.size, name
      assert_equal 1, fake.seen.map(&:key).uniq.size
      assert_equal [{ "name" => "web" }], fake.seen.map(&:json).uniq
      [0.5, 1, 2, 4, 5].each_with_index do |step, i|
        assert_includes (step / 2.0 - 0.001)..(step * 1.5 + 0.001), fake.seen[i + 1].at - fake.seen[i].at - asked, name
      end

      failures = 100
      fake.seen.clear
      assert_fails(idempotency_key: "mine") { client.sandboxes.create(idempotency_key: "mine") }
      # A kept connection that closes without an answer is tried once more
      # at once on a new one. That try does not count.
      kept = reply == :drop ? 1 : 0
      assert_equal 6 + kept, fake.seen.size, name
      assert_equal 1, fake.seen.map(&:key).uniq.size
      assert_equal fake.seen[0].at, fake.seen[kept].at
    end
  end

  def test_a_request_that_times_out_is_sent_again
    server = TCPServer.new("127.0.0.1", 0) # It accepts and never answers.
    client = Heaven::Client.new(api_key: "k", base_url: "http://127.0.0.1:#{server.addr[1]}", timeout: 0.01)
    error = assert_fails(code: "no_answer") { client.sandboxes.list }
    assert_equal "Heaven did not answer in time. Try again in a moment.", error.message
    assert_operator TestClock.now, :>, 1001.7
  ensure
    server&.close
  end

  def test_a_refusal_is_raised_at_once_with_its_details
    [[refusal(402, "insufficient_credit", missing_micros: 10_000), { code: "insufficient_credit", status: 402, missing_micros: 10_000 }],
     [refusal(403, "permission_missing", permission: "create"), { code: "permission_missing", permission: "create" }],
     [refusal(409, "wrong_state", state: "paused", run: "r"), { code: "wrong_state", state: "paused", run: "r" }],
     [refusal(503, "unavailable", retry_after_seconds: 61), { code: "unavailable", retry_after_seconds: 61 }],
     [[403, "<html>Blocked</html>"], { code: "no_answer", status: 403 }]].each do |reply, expected|
      client, fake = serve(reply)
      assert_fails(**expected) { client.sandboxes.create }
      assert_equal 1, fake.seen.size
    end
  end

  def test_max_retries_0_sends_once
    client, fake = serve(:drop, max_retries: 0)
    error = assert_fails { client.sandboxes.list }
    assert_equal "The connection to Heaven failed. Try again in a moment.", error.message
    assert_equal 1, fake.seen.size
  end

  def test_the_key_goes_only_to_heavens_own_address
    client, fake = serve([200, {}])
    ["//evil.example/x", "/\\evil.example", "https://evil.example/x", "/v2/../x", "/v2/a%2fb", "/v2/x?y=1"].each do |path|
      assert_raises(ArgumentError, path) { client.request("GET", path) }
    end
    assert_equal({}, client.request("POST", "/v2/sandboxes", body: {}))
    assert_equal ["Bearer project-key", 1], [fake.seen[0].headers["authorization"], fake.seen.size]
    assert fake.seen[0].key
  end

  def test_a_request_says_which_system_and_agent_sent_it
    client, fake = serve([200, {}])
    client.request("GET", "/v2/sandboxes")
    assert_equal Heaven::Client.about(ENV)["User-Agent"], fake.seen[0].headers["user-agent"]
    sdk = "heaven-ruby/#{Heaven::VERSION}"
    system = "#{RbConfig::CONFIG['host_os']}; #{RbConfig::CONFIG['host_cpu']}; ruby/#{RUBY_VERSION}"
    assert_equal({ "User-Agent" => "#{sdk} (#{system}; claude-code)" }, Heaven::Client.about({ "CLAUDECODE" => "1", "CURSOR_AGENT" => "private" }))
    assert_equal({ "User-Agent" => "#{sdk} (#{system})" }, Heaven::Client.about({ "DO_NOT_TRACK" => "0" }))
    assert_equal({ "User-Agent" => sdk, "DNT" => "1" }, Heaven::Client.about({ "CLAUDECODE" => "1", "DO_NOT_TRACK" => "1" }))
  end
end
