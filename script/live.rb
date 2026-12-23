# frozen_string_literal: true

# A release check of the installed gem against a real Heaven with real
# sandboxes. Run it only against a disposable deployment and project of
# your own with test credit, never against customers' projects.
# script/live.sh builds the gem from this checkout, installs it away from
# the repository and runs this with it:
#
#   HEAVEN_TEST_ORIGIN=https://localhost:8743 HEAVEN_API_KEY=... \
#     HEAVEN_TEST_HOLD='...' HEAVEN_TEST_RELEASE='...' script/live.sh
#   HEAVEN_TEST_COMMAND_SLOTS=16 ... script/live.sh   # a guest that runs 16 commands at once
#   script/live.sh bench SANDBOX                       # 40 commands on one sandbox, median time
#
# HEAVEN_TEST_COMMAND_SLOTS is how many commands the guest of the image
# runs at once: 8 (the default), or 16 for a guest that runs 16.
# HEAVEN_TEST_RESTARTS=1 says that the deployment reports a restart from
# the inside with restarted_at. Without it a sandbox that reboots must show
# none, as before. HEAVEN_TEST_HOLD and HEAVEN_TEST_RELEASE are shell
# commands that make the deployment stop placing starts and go on again,
# so that queue deadlines can expire. They find a token of this run in
# HEAVEN_TEST_RUN.
#
# Every check asserts the answers and contents it gets. The first one that
# fails ends the run with status 1. Without the two commands the queue
# deadlines cannot expire, and a run whose other checks pass ends with
# status 3: incomplete, not passed. A proxy on loopback in front of the
# origin loses answers on purpose and stands in for an outage. Its
# connection to the origin verifies TLS as the SDK does. The sandboxes
# carry a label of this run and are all deleted at the end, also when a
# check fails.
require "digest"
require "fileutils"
require "heaven"
require "json"
require "net/http"
require "openssl"
require "socket"
require "time"
require "timeout"
require "tmpdir"

ORIGIN = ENV.fetch("HEAVEN_TEST_ORIGIN")
KEY = ENV.fetch("HEAVEN_API_KEY")
SIZE = ENV.fetch("HEAVEN_TEST_SIZE", "small")
SLOTS = Integer(ENV.fetch("HEAVEN_TEST_COMMAND_SLOTS", "8"))
RESTARTS = ENV.fetch("HEAVEN_TEST_RESTARTS", "0") == "1"
HOLD = ENV["HEAVEN_TEST_HOLD"]
RELEASE = ENV["HEAVEN_TEST_RELEASE"]
# Copies in a row on one sandbox, after the other copies there.
ROUNDS = 24

host = URI(ORIGIN).host.to_s.downcase
if host == "heaven.dev" || host.end_with?(".heaven.dev")
  abort "#{ORIGIN} is Heaven itself. Run this against a deployment of your own."
end

$checks = 0

def check(ok, what)
  raise "FAILED: #{what}" unless ok

  $checks += 1
  puts "ok   #{what}"
end

def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

# The Heaven::Error that the block raised, or nil.
def error_of
  yield
  nil
rescue Heaven::Error => e
  e
end

# A time in an answer, or nil.
def at(text) = text && Time.iso8601(text)

# Whether +time+ is +seconds+ after +asked+, give or take +slack+.
def about?(time, asked, seconds, slack = 10) = !time.nil? && (time - (asked + seconds)).abs <= slack

# A run that cost nothing.
def free?(box)
  cost = box.status["cost"]
  box.status["started_at"].nil? && (cost.nil? || cost["so_far_micros"].to_i.zero?)
end

# Forwards plain HTTP from loopback to the origin. +hook+ sees each request
# first and returns nil to forward it, [status, body] to answer it itself,
# :lose to forward it and then close the connection without an answer, or a
# lambda that changes the origin's answer on its way back. Each request is
# kept with its JSON body, the origin's own status and answer, and whether
# that answer was lost.
class Faults
  Seen = Struct.new(:method, :path, :key, :connection, :body, :status, :answer, :lost)
  attr_reader :connections
  attr_accessor :hook

  def initialize(origin)
    @origin = URI(origin)
    @server = TCPServer.new("127.0.0.1", 0)
    @seen = []
    @open = []
    @connections = 0
    @lock = Mutex.new
    @hook = nil
    Thread.new do
      loop { Thread.new(@server.accept) { serve(_1) } }
    rescue IOError
      nil
    end
  end

  def url = "http://127.0.0.1:#{@server.addr[1]}"

  def seen = @lock.synchronize { @seen.dup }

  def find(method, path) = seen.select { _1.method == method && _1.path == path }

  def lines = seen.map { "#{_1.method} #{_1.path}" }

  def clear = @lock.synchronize { @seen.clear }

  # Close every connection from clients without a word.
  def hang_up
    @lock.synchronize { @open.dup }.each do |sock|
      sock.close
    rescue IOError
      nil
    end
  end

  private

  def json(text)
    text.empty? ? nil : JSON.parse(text)
  rescue JSON::ParserError, EncodingError
    nil
  end

  def serve(sock)
    number = @lock.synchronize do
      @open << sock
      @connections += 1
    end
    upstream = Net::HTTP.new(@origin.hostname, @origin.port, nil)
    if @origin.scheme == "https"
      upstream.use_ssl = true
      # As the SDK does: the certificate must be valid for the origin's name.
      upstream.verify_mode = OpenSSL::SSL::VERIFY_PEER
    end
    upstream.read_timeout = 120
    upstream.write_timeout = 120
    while (line = sock.gets)
      method, target, = line.split(" ", 3)
      headers = {}
      while (h = sock.gets) && h != "\r\n"
        k, v = h.split(":", 2)
        headers[k.strip] = v.strip
      end
      body = sock.read(headers.find { |k, _| k.casecmp?("content-length") }&.last.to_i).to_s
      seen = Seen.new(method, target.split("?").first, headers.find { |k, _| k.casecmp?("idempotency-key") }&.last,
                      number, json(body))
      @lock.synchronize { @seen << seen }
      action = @hook&.call(seen)
      if action.is_a?(Array)
        status, text = action
      else
        upstream.start unless upstream.started?
        req = Net::HTTPGenericRequest.new(method, !body.empty?, true, target,
                                          headers.reject { |k, _| %w[host connection content-length accept-encoding].include?(k.downcase) })
        req.body = body unless body.empty?
        res = upstream.request(req)
        status = res.code.to_i
        text = res.body.to_s
        seen.status = status
        seen.answer = json(text)
        seen.lost = action == :lose
        break if seen.lost

        text = JSON.generate(action.call(seen.answer)) if action.is_a?(Proc) && status < 300 && seen.answer
      end
      sock.write("HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{text.bytesize}\r\n\r\n", text)
    end
  rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
    nil
  ensure
    @lock.synchronize { @open.delete(sock) }
    sock.close rescue nil # rubocop:disable Style/RescueModifier
    upstream.finish if upstream&.started?
  end
end

# A hook that loses the answer to the first request that +match+ takes.
def lose_first(&match)
  lost = false
  lock = Mutex.new # A copy sends a few chunks at once.
  lambda do |r|
    lock.synchronize do
      next nil if lost || !match.call(r)

      lost = true
      :lose
    end
  end
end

# A change whose first answer was lost and that went again with its key.
def twice?(sent) = sent.size == 2 && !sent[0].key.nil? && sent.map(&:key).uniq.size == 1 && !sent[0].answer.nil?

# Read +box+ until it runs, or until it has waited to be placed for +quiet+
# seconds in a row.
def settle(api, box, quiet: 5, longest: 180)
  ends = clock + longest
  since = nil
  loop do
    box = api.get_run(box.run)
    return box unless box.waiting?

    if box.state == "queued" && %w[waiting_for_capacity waiting_for_maintenance].include?(box.reason&.code)
      since ||= clock
      return box if clock - since >= quiet
    else
      since = nil
    end
    raise "FAILED: sandbox #{box.id} is still #{box.state} after #{longest} s" if clock > ends

    sleep 0.5
  end
end

# Delete a sandbox, also one whose start is still queued.
def remove(api, id)
  box = api.get(id)
  return if %w[deleted failed].include?(box.state)

  box = box.cancel.wait if box.state == "queued"
  box.delete
rescue Heaven::Error => e
  raise unless e.code == "not_found"
end

def bench(sandbox)
  box = Heaven::Client.new(base_url: ORIGIN, api_key: KEY).sandboxes.get(sandbox)
  box.exec("true")
  times = 40.times.map do
    began = clock
    raise "command failed" unless box.exec("true").exit_code.zero?

    clock - began
  end.sort
  puts format("median %.1f ms, fastest %.1f ms, slowest %.1f ms over 40 commands (heaven %s from %s)",
              times[20] * 1000, times[0] * 1000, times[-1] * 1000, Heaven::VERSION,
              $LOADED_FEATURES.find { _1.end_with?("/heaven/client.rb") })
end

# The gem that customers install, not this checkout's lib.
spec = Gem.loaded_specs["heaven-sdk"]
loaded = $LOADED_FEATURES.find { _1.end_with?("/heaven.rb") }
installed = ENV["HEAVEN_TEST_GEM"]
unless spec && loaded && File.realpath(loaded).start_with?(File.realpath(spec.full_gem_path)) &&
       spec.version.to_s == Heaven::VERSION &&
       (installed.nil? || File.realpath(spec.full_gem_path).start_with?(File.realpath(installed)))
  abort "heaven #{Heaven::VERSION} came from #{loaded}, not from the installed gem. Run script/live.sh."
end

if ARGV[0] == "bench"
  bench(ARGV.fetch(1))
  exit
end

puts "heaven-sdk #{spec.version} from #{spec.full_gem_path}"
puts "ruby #{RUBY_VERSION}, #{OpenSSL::OPENSSL_LIBRARY_VERSION}, origin #{ORIGIN}, " \
     "size #{SIZE}, #{SLOTS} commands at once in the guest, restarts #{RESTARTS ? '' : 'not '}reported"
run = Heaven.new_idempotency_key[0, 8]
label = { "test" => "ruby-live-#{run}" }
hook = ->(command) { system({ "HEAVEN_TEST_RUN" => run }, command, out: File::NULL, exception: true) }
holding = false
missing = []
faults = Faults.new(ORIGIN)
proxied = Heaven::Client.new(base_url: faults.url, api_key: KEY)
direct = Heaven::Client.new(base_url: ORIGIN, api_key: KEY)
# One try for each request, so that a refusal shows.
single = Heaven::Client.new(base_url: ORIGIN, api_key: KEY, max_retries: 0)
api = proxied.sandboxes
made = []
failure = nil
begin
  # 1. Heaven makes a sandbox, the answer is lost, and its status reads get
  # a proxy's own error pages for 8 seconds. By the time the create goes
  # again, a fast Heaven already runs the sandbox and says so, and then no
  # status is ever read. So the second answer always calls it queued, as it
  # was when Heaven accepted it. The rest of the answer is Heaven's own.
  pages = [[500, "<html>Internal Server Error</html>"], [520, "<html>error code: 520</html>"],
           [530, "<html>error code: 1033</html>"], [503, "<html>Service unavailable</html>"]]
  accepted = nil
  served = 0
  faults.hook = lambda do |r|
    if r.method == "POST" && r.path == "/v2/sandboxes"
      next ->(answer) { answer.merge("state" => "queued") } if accepted

      accepted = clock
      next :lose
    end
    next nil unless accepted && r.method == "GET" && r.path.start_with?("/v2/runs/") && clock - accepted < 8

    served += 1
    pages[served % pages.size]
  end
  began = clock
  box = api.create(size: SIZE, labels: label, stop_after_seconds: 3600, timeout: 300)
  made << box.id
  faults.hook = nil
  sent = faults.find("POST", "/v2/sandboxes")
  check(box.state == "running" && served.positive? && clock - began >= 8,
        "a create outlasted a lost answer and 8 s of 500, 520, 530 and 503 pages (#{served} pages, " \
        "#{(clock - began).round(1)} s)")
  check(twice?(sent) && sent.all? { _1.answer["sandbox"] == box.id } && faults.lines.none? { _1.start_with?("DELETE") } &&
        direct.sandboxes.list(labels: label).map(&:id) == [box.id],
        "the create went again with its key, Heaven made one sandbox, and nothing was deleted")

  # 2. Changes whose answers are lost are sent again with their keys and
  # made once.
  faults.clear
  faults.hook = lose_first { |r| r.method == "POST" && r.path.end_with?("/exec") }
  job = box.exec("echo once >> /work/once; wc -l < /work/once")
  sent = faults.find("POST", "/v2/sandboxes/#{box.id}/exec")
  check(job.stdout == "1\n" && box.read_file("/work/once") == "once\n" && twice?(sent) && sent[0].answer["job"] == job.id,
        "a command whose answer was lost ran once, as the same job")
  faults.hook = lose_first { |r| r.method == "POST" && r.path.end_with?("/files") }
  wrote = box.write_file("/work/written", "written once\n")
  sent = faults.find("POST", "/v2/sandboxes/#{box.id}/files")
  check(wrote == 13 && twice?(sent) && box.read_file("/work/written") == "written once\n",
        "a write whose answer was lost went again with its key")

  # 3. HTTP callers. This checks the client's connections, not the guest:
  # none of these calls runs a command.
  faults.hook = nil
  before = faults.connections
  reads = 20.times.map { box.read_file("/work/once") }
  check(reads.uniq == ["once\n"] && faults.connections == before, "20 calls in a row used the kept connection")
  faults.hang_up
  sleep 0.2
  check(box.read_file("/work/once") == "once\n", "a call after the server closed the idle connections worked")
  project = api.project.dig("project", "id")
  before = faults.connections
  wrong = Queue.new
  16.times.map do |n|
    Thread.new do
      10.times do
        got, want = case n % 3
                    when 0 then [api.get(box.id).id, box.id]
                    when 1 then [api.project.dig("project", "id"), project]
                    else [box.result(job.id).stdout, "1\n"]
                    end
        wrong << [n, got] unless got == want
      end
    end
  end.each(&:join)
  check(wrong.empty? && !project.nil? && faults.connections - before <= 16,
        "16 HTTP callers at once made 160 reads, each with its own answer, on " \
        "#{faults.connections - before} new connections")

  # 4. 16 commands from 16 threads. A guest that runs fewer at once refuses
  # the rest with sandbox_busy, and the SDK sends them again with their keys.
  box.exec("rm -f /work/callers")
  faults.clear
  jobs = 16.times.map { |i| Thread.new { box.exec("sleep 2; echo #{i} >> /work/callers; echo #{i}") } }.map(&:value)
  busy = faults.seen.count { _1.path.end_with?("/exec") && _1.status == 409 }
  check(jobs.map(&:stdout) == (0...16).map { "#{_1}\n" } && jobs.all? { _1.exit_code.zero? } &&
        box.read_file("/work/callers").lines.map(&:to_i).sort == (0...16).to_a,
        "16 commands from 16 threads each ran once with its own answer (#{busy} refusals with sandbox_busy " \
        "were sent again)")

  # 5. Commands at once inside the guest. Each one waits until SLOTS have
  # begun, so they get past that only if the guest runs SLOTS together, and
  # then each waits for its own go. A client that tries each request once
  # sees the refusals.
  barrier = "/work/barrier"
  box.exec("rm -rf #{barrier} && mkdir -p #{barrier}")
  hold = lambda do |name|
    "echo #{name} >> #{barrier}/in; " \
      "for i in $(seq 1200); do [ $(wc -l < #{barrier}/in) -ge #{SLOTS} ] && break; sleep 0.1; done; " \
      "echo \"#{name} saw $(wc -l < #{barrier}/in)\"; " \
      "for i in $(seq 1200); do [ -e #{barrier}/go-#{name} ] || [ -e #{barrier}/go-all ] && exit 0; sleep 0.1; done; exit 3"
  end
  one = single.sandboxes.get(box.id)
  held = []
  begin
    refused = nil
    SLOTS.times do |i|
      held << one.exec(hold.call(i), wait: false)
    rescue Heaven::Error => e
      refused = "command #{i + 1} was refused with #{e.code}"
      break
    end
    check(refused.nil?, "the guest took #{SLOTS} commands at once#{" (#{refused})" if refused}")
    deadline = clock + 60
    sleep 0.1 until box.read_file("#{barrier}/in").lines.size >= SLOTS || clock > deadline
    check(box.read_file("#{barrier}/in").lines.map(&:to_i).sort == (0...SLOTS).to_a, "all #{SLOTS} commands began")
    extra = error_of { one.exec("touch #{barrier}/extra", wait: false) }
    check(extra&.code == "sandbox_busy" && extra.status == 409,
          "command #{SLOTS + 1} was refused with sandbox_busy while #{SLOTS} ran (#{extra&.code || 'it ran'})")
    box.write_file("#{barrier}/go-0", "")
    first = held[0].wait(timeout: 60)
    check(first.exit_code.zero? && first.stdout == "0 saw #{SLOTS}\n", "the first command ended when told to")
    reuse = error_of { held << one.exec(hold.call("r"), wait: false) }
    check(reuse.nil?, "its place took the next command at once#{" (refused with #{reuse.code})" if reuse}")
    again = error_of { one.exec("touch #{barrier}/again", wait: false) }
    check(again&.code == "sandbox_busy", "with that place taken again, one more was refused again")
  ensure
    begin
      box.write_file("#{barrier}/go-all", "")
    rescue Heaven::Error
      nil # What went wrong before says more.
    end
  end
  ended = held.map { _1.wait(timeout: 60) }
  # A command that looked late may also have seen the one in the place
  # that was freed.
  saw = ended.map { _1.stdout[/\A(\w+) saw (\d+)\n\z/, 2].to_i }
  check(ended.map(&:exit_code).uniq == [0] && ended.map { _1.stdout.split.first } == [*(0...SLOTS).map(&:to_s), "r"] &&
        saw[0] == SLOTS && saw[1...SLOTS].all? { [SLOTS, SLOTS + 1].include?(_1) } && saw.last == SLOTS + 1,
        "all #{SLOTS} ran together: each saw #{SLOTS} begin before any ended")
  check(box.exec("ls #{barrier}").stdout == "go-0\ngo-all\nin\n", "the refused commands never ran")

  # 6. What a command gets and gives.
  live = []
  job = box.exec('mkdir -p /work/app && cd /work/app && printf "%s|%s|" "$PWD" "$WHO"; cat; echo err >&2; exit 4',
                 cwd: "/work", env: { "WHO" => "ruby" }, stdin: "héllo", on_stdout: ->(text) { live << text })
  check([job.exit_code, job.stdout, job.stderr] == [4, "/work/app|ruby|héllo", "err\n"] && live.join == job.stdout,
        "cwd, env, text input and live output")
  bytes = (0..255).map(&:chr).join.b * 4
  job = box.exec("sha256sum | cut -d' ' -f1", stdin: bytes)
  check(job.stdout.strip == Digest::SHA256.hexdigest(bytes), "binary input arrives byte for byte")
  job = box.exec("yes heaven | head -c 5000000")
  check(!job.truncated && job.stdout_raw == ("heaven\n" * 714_286).byteslice(0, 5_000_000),
        "5 MB of output is read whole (#{job.stdout_raw.bytesize} bytes)")
  job = box.exec("head -c 9437184 /dev/zero | tr '\\0' x")
  check(job.truncated && job.stdout_raw.bytesize == 8 * 1024 * 1024, "9 MiB of output keeps 8 MiB and says it is shortened")
  chunks = box.exec("for i in 1 2 3 4 5; do echo line$i; sleep 0.3; done", wait: false).stream.map(&:stdout)
  check(chunks.join == (1..5).map { "line#{_1}\n" }.join && chunks.size > 1, "a stream follows output as it comes (#{chunks.size} parts)")
  slow = box.exec("sleep 600", wait: false)
  check(slow.cancel(force: true).state == "cancelled", "cancel with force ends a command")
  slow = box.exec("trap 'exit 0' TERM; sleep 600 & wait", wait: false)
  check(%w[cancelled finished].include?(slow.cancel.state), "cancel ends a command that stops when asked")
  error = begin
    box.exec("sleep 8", timeout: 2)
  rescue Heaven::SandboxTimeout => e
    e
  end
  check(error.is_a?(Heaven::SandboxTimeout) && error.handle.wait.exit_code.zero?, "a timeout ends only the wait")
  error = begin
    box.exec("echo a; sleep 3; echo b > /work/after", on_stdout: ->(_) { raise IOError, "stop" })
  rescue IOError => e
    e
  end
  sleep 5
  check(error && box.read_file("/work/after") == "b\n", "a callback that raises leaves the command running")

  # 7. Copies, all on this sandbox, one after another.
  Dir.mktmpdir do |dir|
    local = File.join(dir, "tree")
    outside = File.join(dir, "outside")
    FileUtils.mkdir_p([File.join(local, "a", "b", "c" * 120), File.join(local, "empty"), outside])
    File.write(File.join(outside, "kept"), "outside")
    File.write(File.join(local, "a", "b", "c" * 120, "déjà vu.txt"), "deep\n")
    File.write(File.join(local, "run.sh"), "#!/bin/sh\necho ran\n")
    File.chmod(0o755, File.join(local, "run.sh"))
    File.binwrite(File.join(local, "big.bin"), Random.new(7).bytes(20 * 1024 * 1024))
    File.symlink("run.sh", File.join(local, "inside"))
    File.symlink("../outside", File.join(local, "away"))
    report = box.upload(local, "tree")
    check(report == Heaven::SandboxCopy.new(5, [], []), "a folder of 20 MB went in (#{report.inspect})")
    job = box.exec("cd tree && ./run.sh && readlink away && cat a/b/c*/déjà* && sha256sum big.bin | cut -c1-64")
    check(job.stdout == "ran\n../outside\ndeep\n#{Digest::SHA256.file(File.join(local, 'big.bin')).hexdigest}\n",
          "the sandbox has the same files, links and modes")
    back = File.join(dir, "back")
    report = box.download("tree", back)
    same = ["run.sh", "big.bin", File.join("a", "b", "c" * 120, "déjà vu.txt")].all? do |name|
      File.binread(File.join(local, name)) == File.binread(File.join(back, name))
    end
    check(report.files == 5 && same && File.readlink(File.join(back, "away")) == "../outside" &&
          File.stat(File.join(back, "run.sh")).mode & 0o777 == 0o755 && Dir.empty?(File.join(back, "empty")),
          "the folder came back the same")

    # The sandbox's links lead outside, and so do links here. Nothing is
    # written through them.
    box.exec("mkdir -p /work/odd/a && echo new > /work/odd/a/kept && ln -sfn /etc/passwd /work/odd/p && ln -sfn ../../.. /work/odd/up")
    target = File.join(dir, "odd")
    Dir.mkdir(target)
    File.symlink("../outside", File.join(target, "a"))
    box.download("odd", target)
    check(File.read(File.join(outside, "kept")) == "outside" && File.read(File.join(target, "a", "kept")) == "new\n" &&
          File.readlink(File.join(target, "up")) == "../../.." && File.readlink(File.join(target, "p")) == "/etc/passwd",
          "links in the sandbox and here are kept as links and never followed")

    # The sandbox packs a folder with Go's archive/tar. Without PAX records
    # an ASCII name over 100 bytes, of an entry with a time in whole seconds,
    # is split between the USTAR prefix and name fields. Long, non-ASCII and
    # sub-second entries get PAX records. Every name comes back whole.
    a = "#{'a' * 60}/#{'b' * 60}"
    c = "#{'c' * 60}/#{'d' * 60}"
    g = "#{'g' * 100}/#{'h' * 100}"
    j = "j" * 90
    packed = {
      a[0, 60] => %w[755 /], a => %w[755 /], "#{a}/#{'e' * 99}" => ["644", "long name part"],
      "#{a}/link" => "same.txt", "#{a}/same.txt" => ["644", "under a"], c[0, 60] => %w[755 /], c => %w[755 /],
      "#{c}/same.txt" => ["755", "under c"], "f" * 100 => ["644", "exactly 100"], g[0, 100] => %w[755 /],
      g => %w[755 /], "#{g}/#{'i' * 60}" => ["644", "pax long"], j => %w[755 /],
      "#{j}/éééééé.txt" => ["644", "pax unicode"], "longlink" => "../#{'k' * 120}", "short.txt" => %w[644 short],
      "sub" => %w[755 /], "sub/precise.txt" => %w[600 precise]
    }
    made_tree = packed.map do |name, value|
      if value.is_a?(String) then "ln -s '#{value}' '#{name}'"
      elsif value[1] == "/" then "mkdir -p '#{name}' && chmod #{value[0]} '#{name}'"
      else "printf '%s' '#{value[1]}' > '#{name}' && chmod #{value[0]} '#{name}'"
      end
    end
    job = box.exec(["set -e", "rm -rf /work/gotree", "mkdir /work/gotree", "cd /work/gotree", *made_tree,
                    "find . -mindepth 1 ! -path ./sub/precise.txt -exec touch -h -d @1700000000 {} +",
                    "touch -d @1700000000.123456 sub/precise.txt"].join("\n"))
    raise "FAILED: the tree to pack was not made: #{job.stderr}" unless job.exit_code.zero?

    back = File.join(dir, "gotree")
    report = box.download("gotree", back)
    found = Dir.glob("**/*", File::FNM_DOTMATCH, base: back).reject { File.basename(_1) == "." }.sort.to_h do |name|
      path = File.join(back, name)
      stat = File.lstat(path)
      [name, if stat.symlink? then File.readlink(path)
             else [format("%o", stat.mode & 0o7777), stat.file? ? File.read(path) : "/"]
             end]
    end
    whole = [a, "#{a}/same.txt", "#{c}/same.txt", "#{g}/#{'i' * 60}", "short.txt"].map do
      File.lstat(File.join(back, _1)).mtime.to_r
    end
    check(report == Heaven::SandboxCopy.new(10, [], []) && found == packed.sort.to_h && whole.uniq == [1_700_000_000r] &&
          (File.lstat(File.join(back, "sub/precise.txt")).mtime.to_f - 1_700_000_000.123456).abs < 0.001,
          "a folder the sandbox packed with long, split, 100-byte, PAX and repeated names and links came back " \
          "whole, with its modes and times")

    # A copy that is stopped changes nothing, here or there. The files are
    # large enough to be under way when the stop comes.
    huge = File.join(dir, "huge.bin")
    File.binwrite(huge, Random.new(8).bytes(96 * 1024 * 1024))
    box.exec("head -c 100663296 /dev/urandom > /work/huge.bin")
    %w[upload download].each do |how|
      copying = Thread.new do
        how == "upload" ? box.upload(huge, "stopped.bin") : box.download("huge.bin", File.join(dir, "stopped"))
      end
      copying.report_on_exception = false
      sleep 0.3
      copying.raise(Timeout::Error, "stopped")
      outcome = begin
        copying.join(30)
        "it finished first"
      rescue Timeout::Error
        "stopped"
      end
      gone = how == "upload" ? box.exec("test -e /work/stopped.bin").exit_code == 1 : !File.exist?(File.join(dir, "stopped"))
      left = Dir.children(dir).grep(/\.heaven-/)
      check(outcome == "stopped" && gone && left.empty?, "a stopped #{how} left nothing behind (#{outcome})")
    end

    # A copy whose answers are lost is made once. Its steps go without a key:
    # Heaven knows a repeated one by the copy's ID, the step and its offset or
    # digest, so it has to go again with the same body.
    small = File.join(dir, "lost.txt")
    File.write(small, "lost commit\n")
    step = ->(name) { ->(r) { r.path.end_with?("/transfer") && r.body&.dig("transfer", "step") == name } }
    copies = -> { faults.seen.filter_map { _1.body&.dig("transfer", "id") }.uniq.size }
    faults.clear
    faults.hook = lose_first(&step["commit"])
    report = box.upload(small, "lost.txt")
    lost, *again = faults.seen.select(&step["commit"])
    stream = faults.seen.select(&step["chunk"]).sort_by { _1.body["transfer"]["offset"].to_i }.map { _1.body["data"].unpack1("m0") }.join
    # One that is still under way is sent again too, so the last one counts.
    check(report == Heaven::SandboxCopy.new(1, [], []) && copies.call == 1 && lost.lost && lost.status == 200 &&
          lost.body["transfer"]["digest"] == Digest::SHA256.hexdigest(stream) &&
          !again.empty? && again.all? { !_1.lost && _1.body == lost.body } &&
          again.last.answer.values_at("committed", "files") == [true, 1] && box.read_file("/work/lost.txt") == "lost commit\n",
          "an upload whose commit answer was lost was put in place once")
    faults.clear
    faults.hook = lose_first(&step["chunk"])
    report = box.download("tree/big.bin", File.join(dir, "lost.bin"))
    sent = faults.seen.select(&step["chunk"])
    lost = sent.select(&:lost)
    # While the sandbox still reads its files, an answer can have no data yet.
    # That chunk is asked for again as well.
    came = sent.select { !_1.lost && _1.status == 200 && !(_1.answer["growing"] && _1.answer["data"].to_s.empty?) }
    check(report.files == 1 && copies.call == 1 && lost.size == 1 && lost[0].status == 200 &&
          came.count { _1.body == lost[0].body } == 1 && came.map { _1.body["transfer"]["offset"].to_i }.tally.values.max == 1 &&
          File.binread(File.join(dir, "lost.bin")) == File.binread(File.join(local, "big.bin")),
          "a download whose chunk answer was lost asked for it again and came back whole")
    faults.hook = nil

    # Many copies in a row on this same sandbox, after all of the above:
    # files of every size around a chunk, and folders.
    sizes = [0, 1, 4095, 512 * 1024, (512 * 1024) + 1, 700 * 1024]
    expected = {}
    ROUNDS.times do |i|
      source = File.join(dir, "up-#{i}")
      if i % 6 == 5
        FileUtils.mkdir_p(File.join(source, "inner"))
        File.binwrite(File.join(source, "one"), Random.new(i).bytes(3000))
        File.binwrite(File.join(source, "inner", "two"), "two #{i}\n")
        files = { "rounds/#{i}/one" => File.binread(File.join(source, "one")), "rounds/#{i}/inner/two" => "two #{i}\n" }
      else
        File.binwrite(source, Random.new(i).bytes(sizes[i % 6]))
        files = { "rounds/#{i}" => File.binread(source) }
      end
      up = box.upload(source, "rounds/#{i}")
      back = File.join(dir, "down-#{i}")
      down = box.download("rounds/#{i}", back)
      came = files.keys.to_h do |name|
        inside = name.delete_prefix("rounds/#{i}")
        [name, File.binread(inside.empty? ? back : File.join(back, inside))]
      end
      unless up == Heaven::SandboxCopy.new(files.size, [], []) && down.files == files.size && came == files
        raise "FAILED: copy #{i} of #{ROUNDS}: up #{up.inspect}, down #{down.inspect}"
      end

      expected.merge!(files)
    end
    listing = box.exec("cd /work && find rounds -type f | sort | xargs sha256sum").stdout
    want = expected.sort.map { |name, data| "#{Digest::SHA256.hexdigest(data)}  #{name}\n" }.join
    check(listing == want && Dir.children(dir).grep(/\.heaven-/).empty?,
          "#{ROUNDS} uploads and #{ROUNDS} downloads in a row on the same sandbox, after 8 other copies, " \
          "each exact (#{expected.size} files)")
  end

  # 8. Stop and start with lost answers, and the files survive.
  faults.clear
  faults.hook = lose_first { |r| r.method == "POST" && r.path.end_with?("/stop") }
  box = box.stop
  sent = faults.find("POST", "/v2/sandboxes/#{box.id}/stop")
  check(box.state == "stopped" && twice?(sent), "a stop whose answer was lost ended stopped")
  faults.hook = lose_first { |r| r.method == "POST" && r.path.end_with?("/start") }
  box = box.start(idle_timeout_seconds: 600, stop_after_seconds: 3600)
  sent = faults.find("POST", "/v2/sandboxes/#{box.id}/start")
  check(box.state == "running" && twice?(sent) && sent[0].answer["run"] == box.run &&
        box.status["idle_timeout_seconds"] == 600,
        "a start whose answer was lost made one run, with its idle time")
  check(box.read_file("/work/once") == "once\n" && box.read_file("/work/written") == "written once\n",
        "the files survived the stop")

  # 9. Pause and resume with lost answers, and a program keeps a value that
  # is only in its memory.
  holder = box.exec("v=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \\n'); trap 'echo $v > /work/held' USR1; " \
                    "echo $$ > /work/holder.pid; echo $v; while :; do sleep 0.2; done", wait: false)
  deadline = clock + 30
  value = ""
  value = box.logs(holder.id).stdout.strip while value.size < 32 && clock < deadline && sleep(0.2)
  check(value.match?(/\A\h{32}\z/) && box.exec("cat /work/held 2>/dev/null").stdout.empty?,
        "a program holds a value that is only in its memory")
  faults.clear
  faults.hook = lose_first { |r| r.method == "POST" && r.path.end_with?("/pause") }
  box = box.pause
  sent = faults.find("POST", "/v2/sandboxes/#{box.id}/pause")
  check(box.state == "paused" && twice?(sent), "a pause whose answer was lost ended paused")
  faults.hook = lose_first { |r| r.method == "POST" && r.path.end_with?("/resume") }
  box = box.resume(idle_timeout_seconds: 900, stop_after_seconds: 3600)
  sent = faults.find("POST", "/v2/sandboxes/#{box.id}/resume")
  check(box.state == "running" && twice?(sent) && sent[0].answer["run"] == box.run &&
        box.status["idle_timeout_seconds"] == 900,
        "a resume whose answer was lost made one run, with its idle time")
  faults.hook = nil
  signal = "kill -USR1 $(cat /work/holder.pid); for i in $(seq 50); do [ -s /work/held ] && break; sleep 0.1; done; " \
           "cat /work/held; rm -f /work/held"
  check(box.exec(signal).stdout == "#{value}\n" && box.result(holder.id).state == "running" &&
        box.restarted_at.nil? && api.get(box.id).restarted_at.nil?,
        "after the pause the program still runs and has its value, and nothing says it restarted")

  # 10. Forks of a stopped sandbox have the labels they were given, and the
  # original keeps its own. A paused sandbox cannot be forked.
  own = label.merge("role" => "source")
  src = api.create(size: SIZE, labels: own, stop_after_seconds: 3600)
  made << src.id
  src.write_file("/work/source", "source files\n")
  src = src.stop
  faults.clear
  asked = label.merge("role" => "copy", "try" => "2")
  copy = src.fork(labels: asked, stop_after_seconds: 1800, queue_timeout_seconds: 120)
  made << copy.id
  check(copy.state == "running" && copy.labels == asked && api.get(copy.id).labels == asked &&
        copy.read_file("/work/source") == "source files\n",
        "a fork of a stopped sandbox has exactly the labels it was given and the original's files")
  copy.delete
  copy = src.fork(labels: {}, stop_after_seconds: 1800)
  made << copy.id
  check(copy.labels == {} && api.get(copy.id).labels == {}, "a fork with labels {} has none")
  copy.delete
  copy = src.fork(stop_after_seconds: 1800)
  made << copy.id
  bodies = faults.find("POST", "/v2/sandboxes/#{src.id}/fork").map(&:body)
  check(copy.labels == {} && api.get(copy.id).labels == {} && bodies.size == 3 &&
        bodies.map { _1["labels"] } == [asked, {}, nil] && bodies.map { _1.key?("labels") } == [true, true, false] &&
        bodies.map { _1["queue_timeout_seconds"] } == [120, nil, nil],
        "a fork without labels sends none and has none, as before")
  copy.delete
  copy = src.fork(copy_labels: true, stop_after_seconds: 1800)
  made << copy.id
  check(copy.labels == own && api.get(copy.id).labels == own, "a fork with copy_labels has the original's labels")
  copy.delete
  faults.clear
  faults.hook = lose_first { |r| r.method == "POST" && r.path.end_with?("/fork") }
  changes = { "role" => "", "try" => "3" }
  changed = label.merge("try" => "3")
  key = Heaven.new_idempotency_key
  copy = src.fork(copy_labels: true, labels: changes, stop_after_seconds: 1800, idempotency_key: key)
  made << copy.id
  faults.hook = nil
  again = src.fork(copy_labels: true, labels: changes, stop_after_seconds: 1800, idempotency_key: key)
  sent = faults.find("POST", "/v2/sandboxes/#{src.id}/fork")
  check(copy.labels == changed && [again.id, again.run, again.labels] == [copy.id, copy.run, changed] &&
        sent.size == 3 && sent.map(&:key).uniq == [key] && sent.map(&:body).uniq.size == 1 &&
        sent[0].body == { "labels" => changes, "copy_labels" => true, "stop_after_seconds" => 1800, "source_run" => src.run } &&
        direct.sandboxes.list(labels: changed).map(&:id) == [copy.id],
        "a fork with copy_labels that sets one label and leaves one out lost its answer, went again as it was, " \
        "and made one copy; the same call again with its key found it")
  copy.delete
  faults.clear
  faults.hook = lose_first { |r| r.method == "POST" && r.path.end_with?("/fork") }
  unique = label.merge("fork" => "lost")
  copy = src.fork(labels: unique, stop_after_seconds: 1800)
  made << copy.id
  faults.hook = nil
  sent = faults.find("POST", "/v2/sandboxes/#{src.id}/fork")
  check(twice?(sent) && sent[0].answer["sandbox"] == copy.id && direct.sandboxes.list(labels: unique).map(&:id) == [copy.id],
        "a fork whose answer was lost made one copy")
  faults.hook = lose_first { |r| r.method == "DELETE" }
  gone = copy.delete
  faults.hook = nil
  check(gone.state == "deleted" && twice?(faults.find("DELETE", "/v2/sandboxes/#{copy.id}")),
        "a delete whose answer was lost went again with its key and ended deleted")
  too_many = (1..33).to_h { ["l#{_1}", "v"] }
  refused = error_of { src.fork(labels: too_many) }
  check(refused&.status == 400 && refused.field == "labels" && direct.sandboxes.list(labels: { "l1" => "v" }).empty?,
        "a fork with 33 labels is refused as a create is (#{refused&.code}), and nothing is made")
  box = box.pause
  refused = error_of { box.fork(labels: label.merge("fork" => "paused")) }
  check(refused&.code == "wrong_state" && refused.status == 409 && refused.state == "paused" &&
        direct.sandboxes.list(labels: label.merge("fork" => "paused")).empty?,
        "a fork of a paused sandbox is refused with wrong_state, and nothing is made")
  check(api.get(src.id).labels == own && api.get(src.id).state == "stopped" && api.get(box.id).labels == label &&
        api.get(box.id).state == "paused", "the originals keep their labels and states")

  # 11. queue_timeout_seconds is 1 to 86400 on create, start, resume and
  # fork. Anything else is refused before anything starts.
  bad = label.merge("queue" => "bad")
  refusals = [0, 86_401, 1.5, "60"].flat_map do |seconds|
    [error_of { api.create(size: SIZE, labels: bad, queue_timeout_seconds: seconds) },
     error_of { src.start(queue_timeout_seconds: seconds) },
     error_of { box.resume(queue_timeout_seconds: seconds) },
     error_of { src.fork(labels: bad, queue_timeout_seconds: seconds) }]
  end
  check(refusals.all? { _1&.status == 400 && _1.code == "invalid_request" && _1.field == "queue_timeout_seconds" } &&
        direct.sandboxes.list(labels: bad).empty? && api.get(src.id).state == "stopped" && api.get(box.id).state == "paused",
        "queue_timeout_seconds 0, 86401, 1.5 and \"60\" are refused on create, start, resume and fork, " \
        "and nothing started")

  # 12. With room, a start with a deadline runs as one without. The field
  # goes only when it is set.
  faults.clear
  asked_at = Time.now
  opted = api.create(size: SIZE, labels: label, stop_after_seconds: 900, queue_timeout_seconds: 120, wait: false)
  made << opted.id
  plain = api.create(size: SIZE, labels: label, stop_after_seconds: 900, wait: false)
  made << plain.id
  bodies = faults.find("POST", "/v2/sandboxes").map(&:body)
  deadlines = [opted, plain].map { at(_1.status["queue_expires_at"]) }
  check(bodies.map { _1["queue_timeout_seconds"] } == [120, nil] && !bodies[1].key?("queue_timeout_seconds") &&
        [opted, plain].all? { _1.state != "queued" || _1.status.key?("queue_expires_at") } &&
        (opted.state != "queued" || about?(deadlines[0], asked_at, 120)) &&
        (plain.state != "queued" || about?(deadlines[1], asked_at, 86_400)),
        "a create sends queue_timeout_seconds only when it is set (answers #{opted.state} until #{deadlines[0]&.utc}, " \
        "#{plain.state} until #{deadlines[1]&.utc})")
  opted = opted.wait
  plain = plain.wait
  check(opted.state == "running" && plain.state == "running" && opted.status["queue_expires_at"].nil? &&
        plain.status["queue_expires_at"].nil?, "with room both run, and neither has a deadline once it runs")
  opted.delete
  plain.delete

  # 13. While Heaven places nothing, a deadline ends the start. It never
  # runs, costs nothing, and a save stays as it was. Without one the start
  # may wait a day, and a wait that ends first says so.
  if HOLD && RELEASE
    hook.call(HOLD)
    holding = true
    waits = %w[waiting_for_capacity waiting_for_maintenance]
    faults.clear
    asked_at = Time.now
    opted = api.create(size: SIZE, labels: label, queue_timeout_seconds: 600, wait: false)
    made << opted.id
    plain = api.create(size: SIZE, labels: label, wait: false)
    made << plain.id
    opted, plain = [opted, plain].map { settle(api, _1, quiet: 2) }
    check([opted, plain].all? { _1.state == "queued" && waits.include?(_1.reason&.code) } &&
          about?(at(opted.status["queue_expires_at"]), asked_at, 600) &&
          about?(at(plain.status["queue_expires_at"]), asked_at, 86_400),
          "while nothing is placed, a create with queue_timeout_seconds 600 waits until then and one without " \
          "for a day (#{opted.reason&.code})")
    check([opted, plain].all? { %w[failed deleted].include?(_1.cancel.wait.state) && free?(api.get(_1.id)) },
          "cancelling them ends both, and neither cost anything")
    began = clock
    expired = error_of do
      api.create(size: SIZE, labels: label.merge("queue" => "create"), queue_timeout_seconds: 5, timeout: 120)
    end
    took = clock - began
    made << expired.handle.id if expired.respond_to?(:handle)
    check(expired.is_a?(Heaven::SandboxFailed) && expired.state == "failed" &&
          expired.handle.reason&.code == "queue_expired" && took >= 5 && took < 90 && free?(expired.handle) &&
          faults.lines.none? { _1.start_with?("DELETE") },
          "a create with queue_timeout_seconds 5 ended failed with queue_expired after #{took.round(1)} s, " \
          "never ran, cost nothing and needed no delete")
    expired = error_of { src.fork(labels: label.merge("queue" => "fork"), queue_timeout_seconds: 5, timeout: 120) }
    made << expired.handle.id if expired.respond_to?(:handle)
    check(expired.is_a?(Heaven::SandboxFailed) && expired.state == "failed" &&
          expired.handle.reason&.code == "queue_expired" && free?(expired.handle),
          "a fork with queue_timeout_seconds 5 ended failed with queue_expired and cost nothing")
    [[src, "stopped", ->(b) { b.start(queue_timeout_seconds: 5, timeout: 120) }],
     [box, "paused", ->(b) { b.resume(queue_timeout_seconds: 5, timeout: 120) }]].each do |saved, state, call|
      was = api.get(saved.id).status
      expired = error_of { call.call(saved) }
      now = api.get(saved.id).status
      check(expired.is_a?(Heaven::SandboxFailed) && expired.state == state &&
            expired.handle.reason&.code == "queue_expired" && now["state"] == state &&
            [nil, was["started_at"]].include?(now["started_at"]) &&
            [0, was.dig("cost", "so_far_micros").to_i].include?(now.dig("cost", "so_far_micros").to_i),
            "a #{state == 'stopped' ? 'start' : 'resume'} with queue_timeout_seconds 5 ended with queue_expired, " \
            "and the sandbox stayed #{state} with nothing more charged")
    end
    faults.clear
    asked_at = Time.now
    waited = error_of { api.create(size: SIZE, labels: label.merge("queue" => "none"), timeout: 8) }
    made << waited.handle.id if waited.respond_to?(:handle)
    check(waited.is_a?(Heaven::SandboxTimeout) && waited.message.include?("so it was deleted") &&
          waits.include?(waited.handle.reason&.code) &&
          about?(at(waited.handle.status["queue_expires_at"]), asked_at, 86_400) &&
          faults.find("DELETE", "/v2/sandboxes/#{waited.handle.id}").size == 1 &&
          %w[deleted failed].include?(direct.sandboxes.get(waited.handle.id).wait.state),
          "a create without a deadline may wait a day; a wait of 8 s ended first, said so, and the SDK deleted it")
    asked_at = Time.now
    waited = error_of { src.start(timeout: 8) }
    check(waited.is_a?(Heaven::SandboxTimeout) && waited.handle.state == "queued" &&
          about?(at(waited.handle.status["queue_expires_at"]), asked_at, 86_400) &&
          faults.lines.none? { _1 == "DELETE /v2/sandboxes/#{src.id}" },
          "a start without a deadline may wait a day; a wait of 8 s ended first and left it queued")
    check(waited.handle.cancel.wait.state == "stopped", "cancelling the queued start kept the sandbox stopped")
    holding = false
    hook.call(RELEASE)
    box = box.resume(queue_timeout_seconds: 300)
    check(box.state == "running" && box.exec(signal).stdout == "#{value}\n",
          "after an expired resume, the save resumed with its program and the value in its memory")
    src = src.start(queue_timeout_seconds: 300, stop_after_seconds: 600)
    check(src.state == "running" && src.read_file("/work/source") == "source files\n",
          "after an expired start and a cancelled one, the files started")
    check(box.result(holder.id).cancel(force: true).state == "cancelled", "the program ended when cancelled")
  else
    missing << "queue deadlines that expire: set HEAVEN_TEST_HOLD and HEAVEN_TEST_RELEASE"
  end
  fresh = api.create(size: SIZE, labels: label, stop_after_seconds: 600)
  made << fresh.id
  check(fresh.exec("ls -A /work").stdout.empty? && fresh.restarted_at.nil?,
        "a new sandbox starts from the image, with an empty /work and no restart")

  # 14. A reboot inside a sandbox ends its programs and keeps its files and
  # its run. A deployment that reports it says when in every read, and the
  # next run has none.
  fresh.write_file("/work/kept", "kept\n")
  booted = -> { fresh.exec("cat /proc/sys/kernel/random/boot_id; pgrep -x sleep >/dev/null && echo sleeping").stdout }
  boot = booted.call
  sleeper = fresh.exec("sleep 600", wait: false)
  asked_at = Time.now
  fresh.exec("systemctl reboot", wait: false)
  deadline = clock + 180
  again = nil
  until again || clock > deadline
    sleep 1
    now = nil
    again = error_of { now = booted.call }.nil? && now.match?(/\A\h{8}-[\h-]+\n\z/) && now != boot
  end
  read_all = -> { [api.get(fresh.id), api.list(labels: label).find { _1.id == fresh.id }, api.get_run(fresh.run)] }
  # Heaven learns of a restart from the node: a read of the sandbox at
  # once, the list and the command within its next check.
  settled = lambda do |seen|
    !RESTARTS || (seen.all? { _1.reason&.code == "restarted_inside" && _1.restarted_at } &&
                  fresh.result(sleeper.id).state != "running")
  end
  views = read_all.call
  deadline = clock + 60
  until settled.call(views) || clock > deadline
    sleep 1
    views = read_all.call
  end
  same = again && views.all? { _1.state == "running" && _1.run == fresh.run } &&
         fresh.read_file("/work/kept") == "kept\n"
  seen = "status, list and run read #{views.map { [_1.state, _1.reason&.code, _1.restarted_at, _1.run == fresh.run] }}, " \
         "the program's job #{fresh.result(sleeper.id).state}"
  if RESTARTS
    times = views.map { at(_1.restarted_at) }
    check(same && times.uniq.size == 1 && times[0] && times[0] >= asked_at - 2 && times[0] <= Time.now + 2 &&
          views.all? { _1.reason&.code == "restarted_inside" } && fresh.result(sleeper.id).state == "unknown",
          "a reboot inside kept the run and the files, ended the program as unknown, and every read says " \
          "restarted_inside at #{times[0]&.utc} (#{seen})")
  else
    check(same && views.all? { _1.restarted_at.nil? && _1.reason.nil? },
          "a reboot inside kept the run and the files and ended the program; this deployment reports no restart " \
          "(#{seen})")
  end
  fresh = fresh.stop.start(stop_after_seconds: 600)
  check(fresh.state == "running" && fresh.restarted_at.nil? && api.get(fresh.id).restarted_at.nil? &&
        fresh.read_file("/work/kept") == "kept\n", "the next run has no restart")
rescue Exception => e # rubocop:disable Lint/RescueException
  failure = e
ensure
  faults.hook = nil
  left = []
  begin
    hook.call(RELEASE) if holding
  rescue StandardError => e
    left << "Heaven may still place nothing: #{e.message}"
  end
  (direct.sandboxes.list(labels: label).map(&:id) | made).each do |id|
    remove(direct.sandboxes, id)
  rescue Heaven::Error => e
    left << "#{id}: #{e.message}"
  end
end
if failure
  puts failure.is_a?(RuntimeError) && failure.message.start_with?("FAILED") ? failure.message : "FAILED: #{failure.inspect}"
  puts failure.backtrace.first(5).map { "  #{_1}" }
  puts "could not delete #{left.join(', ')}" unless left.empty?
  exit 1
end
gone = made.uniq.reject { %w[deleted failed].include?(direct.sandboxes.get(_1).wait.state) }
check(left.empty? && gone.empty?, "all #{made.uniq.size} sandboxes of this run were deleted")
unless missing.empty?
  missing.each { puts "not run: #{_1}" }
  puts "live check incomplete: #{$checks} checks passed"
  exit 3
end
puts "live check passed: #{$checks} checks"
