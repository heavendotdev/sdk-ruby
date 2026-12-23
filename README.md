# Heaven Ruby SDK

Fast, reliable, and cheap sandboxes for coding agents.

Run code in a Linux VM from Ruby. Commands keep running when you
disconnect, and you can [save the sandbox](https://heaven.dev/docs/saves) for later.

[Quickstart](https://heaven.dev/docs/getting-started) | [Ruby guide](https://heaven.dev/docs/sdks#ruby) | [Prices](https://heaven.dev/docs/spending#prices)

## Installation

```sh
gem install heaven-sdk
```

Or add `gem "heaven-sdk"` to your Gemfile. Use Ruby 3.2 or newer. The SDK
uses only the standard library.

Version 0.10 uses a new API with new names. [Upgrade from 0.7](#upgrade-from-07)
lists them. Earlier versions keep working.

This release supports project sandboxes only. For legacy Computers and
pools, keep [version 0.7.1](https://github.com/heavendotdev/sdk-ruby/tree/v0.7.1)
and use `HEAVEN_DOMAIN=pools.heaven.dev` with a Computer key.
See [Moving from Heaven Computers](https://heaven.dev/docs/pools).

## Run a command

Sign in once, in one of two ways:

- **On your own computer**, [install the CLI](https://heaven.dev/docs/cli#install)
  and run `hvn auth login`. The SDK uses the project you selected. After
  `hvn project use`, restart your program.
- **For apps and CI**, set `HEAVEN_API_KEY` to a [project key](https://heaven.dev/docs/keys#permissions)
  with `create`, `status`, `exec`, `result` and `delete`. Live output also
  needs `logs`, and files need `files`. A key takes precedence over your CLI
  sign-in. For another deployment, also set `HEAVEN_DOMAIN`.

Save this as `first.rb` and run `ruby first.rb`. It prints `Linux`:

```ruby
require "heaven"

api = Heaven::Client.new.sandboxes
api.with_sandbox(stop_after_seconds: 300) do |box|
  job = box.exec("uname -s")
  raise job.stderr unless job.exit_code.zero?

  print job.stdout
end
```

`with_sandbox` deletes its sandbox at the end, also when the sandbox does not
start in time or your block raises. If the delete fails, you get an error and
the sandbox can still be there. A program that is killed deletes nothing.
`stop_after_seconds` limits what that costs: Heaven stops the sandbox 5 minutes
after it started, which ends the charge. Its files stay, for free, until you
delete it.

`exec` takes a command line for bash. When a part of it comes from a
variable, use `exec_argv` with the program and its arguments. Each one
arrives exactly as it is, with spaces, quotes, `$` and `*`:

```ruby
box.exec_argv(["git", "commit", "-m", message], cwd: "/work/app")
```

## Copy files, run and stream

```ruby
api.with_sandbox do |box|
  box.upload("./app", "/work/app")
  job = box.exec("bundle install && bundle exec rake", cwd: "/work/app", env: { "CI" => "1" },
                 on_stdout: ->(text) { $stdout.write(text) }, on_stderr: ->(text) { $stderr.write(text) })
  box.download("/work/app/reports", "./reports")
end
```

**Commands** run in bash as root. `exec` waits until the command ends, however
long it takes. A command that exits with an error is a normal result, so check
`exit_code`. When the exit code does not say why a command ended,
`job.reason.code` does, such as `out_of_memory`. `stdin` gives the command up
to 1 MiB of input: a binary `String` goes byte for byte, any other as text.
`job.stdout` has all the output, up to 8 MiB, and `job.truncated` says when
some of it is missing. A cancelled command can have an exit code too, such as
143 or even 0, so `job.state` says whether it is `finished`. A lost connection
neither stops a command nor runs it twice.

**To end a command**, start it with `wait: false` and call `job.cancel`. What is
left after 10 seconds is killed, or at once with `force: true`. `timeout` ends
only the wait. The command keeps running. So does a command whose
`on_stdout` or `on_stderr` raises: the error ends the wait.

**To limit how long a command may run**, set `execution_timeout_seconds`, from 1
to 86400. Heaven then cancels it, also when nobody waits for it:

```ruby
job = box.exec("bundle exec rake", execution_timeout_seconds: 600)
if job.state == "finished" && job.exit_code.zero?
  puts "The tests passed."
elsif job.reason&.code == "execution_timeout"
  puts "The tests ran for 10 minutes and were cancelled.", job.stdout
else
  puts "The tests failed.", job.stderr
end
```

**Check `state` as well as `exit_code`.** You get the job with its output and its
real exit code, and a program can end with 0 when it is cancelled. Without any
exit code you get `job_failed`, as always, and `error.handle` has the `reason`.

**To stop waiting is not to cancel.** Each of these does one thing:

| What | What it does |
| --- | --- |
| `job.cancel` | Ends the command and everything it started. |
| `timeout` | Ends your wait and raises `Heaven::SandboxTimeout`. The work goes on. A new sandbox that did not start in time is deleted, except by `get_or_create`. |
| `queue_timeout_seconds` | Ends a start that waited this long for room. Nothing runs or costs anything. |
| `execution_timeout_seconds` | Cancels a command that still runs this long after it started. |
| `stdin_timeout_seconds` | Cancels a command whose [open input](#send-input-while-a-command-runs) got nothing for this long. |

**Copies** take a file or a whole folder of any size, with its links and
permissions. Files of the same name are replaced and others stay. Nothing
changes until all of it has arrived, and a download never writes outside the
folder you name. The result, a `Heaven::SandboxCopy`, counts the `files` and
lists what was `skipped` or `changed` meanwhile. A copy that you stop, for
example with `Timeout.timeout`, changes nothing in the sandbox or here, unless it
was already putting the files in place. Look at the path then.

## Send input while a command runs

`stdin` gives a command all of its input at once, up to 1 MiB. To send more, or
to answer a program while it runs, set `stdin_open` instead and write as much as
you like. Close it so that the command reads the end of its input. `exec`
refuses `stdin` and `stdin_open` together, so send the first part with
`write_stdin` too:

```ruby
job = box.exec("sort > sorted.txt", stdin_open: true, stdin_timeout_seconds: 120, wait: false)
File.foreach("names.txt") { |line| job.write_stdin(line) }
job.close_stdin
done = job.wait
raise "#{done.state}: #{done.stderr}" unless done.state == "finished" && done.exit_code.zero?
```

`write_stdin` takes a `String` of any size, a binary one byte for byte. It waits
while the command is slow to read, and `timeout` ends only that wait. It
returns where the input now ends, in bytes from its start.
Threads that share a job write one after another.

A part whose answer was lost goes again, and no byte arrives twice. If
`write_stdin` still raises, for example `no_answer` or `Heaven::SandboxTimeout`,
call it again **with the same bytes** to go on. Until then other input and
`close_stdin` are refused with `stdin_conflict`. The command is never started
again. `stdin_closed` means that the command takes no more. How much of the last
write arrived is then not known, so look at its result.

With `stdin_timeout_seconds`, Heaven cancels the command when your program
dies halfway. Its `state` is then `cancelled`, and its exit code can be 143 or
even 0, so check the `state` before you use the result. If you have nothing to
send for that long, `job.write_stdin("")` says that you are still there.
Without it the input stays open until you close it or the command ends.

**To go on in another program**, or with an `idempotency_key` that was used
before, say where your first write begins. The command may have input that you
have not seen, so `write_stdin` without `at` then raises `stdin_offset` and
sends nothing:

```ruby
job = api.reconnect(File.read("job.json"))
job.write_stdin("", at: 0) # The same input again, from its start.
File.foreach("names.txt") { |line| job.write_stdin(line) } # What arrived is skipped.
job.close_stdin
```

Or go on after what the command has:

```ruby
at = job.stdin_status.offset or raise "The command takes no more input."
job.write_stdin(File.binread("names.txt", nil, at), at: at)
job.close_stdin
```

Bytes before `job.stdin_status.offset` must be the same ones as the first
time, because Heaven skips them without comparing. Let one program write at a
time. `close_stdin(at: offset)` ends the input where it is.

A sandbox that has run since before this feature refuses `stdin_open` with
`sandbox_outdated`, and an older deployment with `invalid_request`. Nothing runs
then. Send up to 1 MiB in `stdin` instead, or stop and start the sandbox. A
pause does not help.

## Read, write and change files

`box.fs` works on the files of a running sandbox. A project key needs the
`files` permission:

```ruby
box.fs.mkdir("/work/app/config", parents: true)
box.fs.write("/work/app/config/site.yml", "debug: true\n")
box.fs.read("/work/app/config/site.yml") # A binary String.
box.fs.copy_from_local("./assets", "/work/app/assets")
box.fs.copy_to_local("/work/app/log", "./log")
box.fs.list("/work/app").each { |entry| puts "#{entry.kind} #{entry.size} #{entry.path}" }
box.fs.search("/work", ".env").map(&:path) # Everything with this in its path below /work.
box.fs.stat("/work/app/Gemfile").size
box.fs.rename("/work/app/a.txt", "/work/app/b.txt")
box.fs.remove("/work/app/b.txt") if box.fs.exist?("/work/app/b.txt")
```

- A relative path starts in `/work`, also the new path of `rename`. The entries
  you get have absolute paths.
- `read` and `write` take a file of any size and keep all of it in memory.
  `copy_to_local` and `copy_from_local` do not, and take folders too. They are
  `box.download` and `box.upload` under another name.
- `write` puts a new file in the place of an old one once all of it has arrived.
  Its folder must be there, and only root can read the new file. A folder is
  never replaced.
- `mkdir` and `rename` replace nothing and raise `path_exists` if something is
  already there. With `parents`, a folder that is there is fine.
- `list` and `search` read every page. `search` looks for plain text, in upper
  and lower case as written. A folder that matches brings all that is in it.
- `stat` raises `path_not_found` if nothing is there, and `exist?` returns
  `false`. The code `not_found` is about the sandbox, or comes from a Heaven
  without these calls.
- `remove` takes a file, a link or an empty folder, and never what is inside a
  folder.

`edit` replaces a text that is in the file exactly once. An empty new text
takes it out. Pass the digest of the file as you read it, and a file that
changed since is left alone:

```ruby
require "digest"

path = "/work/app/config.yml"
digest = Digest::SHA256.hexdigest(box.read_file(path))
digest = box.fs.edit(path, "debug: true", "debug: false", expected_sha256: digest)
```

It returns the digest of the new content for the next edit, and raises
`no_answer` rather than return none. An edit takes up to
1 MiB of old and new text together, in a file of up to 1 MiB before and after. A
new file takes the old one's place, so another hard link to it keeps the old
content.

**A `write` of more than 1 MiB** goes as a copy in several requests. The SDK
chooses by the size before it sends anything, and never tries the other way after
a failure. Three things differ from a smaller one:

- It takes no `idempotency_key`. With one it raises `invalid_request`, and
  nothing is sent.
- If `outcome_unknown?` is true after an error, the file may have been written.
  There is no key to find out with, so look at the path before you write again.
- It raises `file_refused` if there is a link at the path. A smaller file
  replaces the link itself. The SDK looks right before it sends the file, so do
  not let another program make a link there meanwhile.

A sandbox that was started before Heaven had `box.fs` answers
`sandbox_outdated`. Stop and start it. A pause does not help.

`box.read_file` and `box.write_file` still carry a whole file of up to 1 MiB.

## Keep a sandbox

`create` waits up to 5 minutes for the sandbox to run. If it does not start
in time, `create` deletes it and raises, so nothing can start later and
cost money unnoticed. Set `timeout`, in seconds, to wait for longer. A sandbox
that an [`idempotency_key`](#errors-and-retries) of yours finds in use is kept.

```ruby
box = api.create("web", labels: { team: "web" })
box = box.pause # Keeps memory, programs and files.
box = box.resume
box = box.stop # Keeps the files.
copy = box.fork("web-copy", labels: { team: "web", try: "2" })
[box, copy].each(&:delete)
```

`labels` on `fork` are all the labels of the copy, and `labels: {}` gives it
none. Without `labels` it has none either. `copy_labels: true` gives it the
labels the original has when Heaven accepts the fork instead, and `labels`
then changes them: a value sets one and `""` leaves one out. That needs the
`status` permission, and a repeat with the same `idempotency_key` gets the
same copy with the same labels, also after the original's changed. The
labels of the original never change. Only a stopped sandbox can be forked.

```ruby
copy = box.fork("web-try-3", copy_labels: true, labels: { try: "3", owner: "" })
```

`box.state` is `queued`, `starting`, `running`, `pausing`, `stopping`,
`deleting`, `paused`, `stopped`, `deleted` or `failed`. When it is not what
you asked for, `box.reason` has a `code` and a `message`. `box.status` is the
whole answer of the API, including the price and the times. Storage is free.

A `reboot` or a crash inside a running sandbox restarts its system. Its run
and charge go on, its programs end and its files are kept. Then
`box.restarted_at` says when, as RFC 3339 text, and `box.reason.code` is
`restarted_inside`. It is `nil` after a pause and resume, on the next run,
and from a Heaven that does not report restarts. `node_not_responding` means
that the node the sandbox runs on does not answer, and `not_responding` that
the sandbox itself hangs. Neither changes its `state`, and a stop waits for
the node. The SDK does nothing else about any of them.

A nested sandbox can only stop, because its memory cannot be saved.

A sandbox runs until you stop or pause it. You can have it pause when nothing
uses it, or set an end time. Both can change at any time:

```ruby
box.update(idle_timeout_seconds: 3600) # Pause it after an hour without use. 0 is never.
box.update(stop_after_seconds: 7200) # Stop it 2 hours after it started. 0 is never.
```

A paused sandbox can also start from its files alone. Its programs are lost:
`box.start(discard_memory: true)`.

`create`, `start`, `resume` and `fork` also take `idle_timeout_seconds`,
`stop_after_seconds` and `queue_timeout_seconds`. The last one is how long,
from 1 to 86400 seconds, Heaven may keep the start waiting for room. Then the
start ends without running or costing anything. Without it a start can wait in
the queue for 24 hours. A start that waited that long raises
`Heaven::SandboxFailed` with the reason `queue_expired`, and a stopped or
paused sandbox stays as it was. `Heaven::SandboxTimeout` means instead that
your wait ended first.

## Go on after a restart

`get_or_create` finds a sandbox by its name, or creates it with the options of
`create`:

```ruby
box, created = api.get_or_create("web", size: "small")
box = box.wait # It can still be starting, pausing or stopping.
box = box.resume if box.state == "paused" # Goes on with its programs.
box = box.start if box.state == "stopped" # Starts from its files.
box.upload("./app", "/work/app") if created
```

A sandbox that is there stays as it is: the options are not applied, and it
is not started. If another program creates it first, you get that one. `create`
still refuses a name that is taken. `get_or_create` takes only a name, and
raises `ArgumentError` for the ID of a sandbox. `api.get` takes both.

`get_or_create` never deletes a sandbox, also not one that it created and that
does not start in time, because another program can be using it by then. The
error has it as `error.handle` and names its ID. It can still start, run and
cost money until you stop or delete it.

A command goes on when your program ends. Save its reference, and any
program with a key of the project can go on with it:

```ruby
job = box.exec("bundle exec rake", wait: false)
File.write("job.json", JSON.generate(job.reference))

# Later, or on another computer:
job = api.reconnect(File.read("job.json"))
job.stream do |chunk|
  warn "Some output is missing." if chunk.truncated
  $stdout.write(chunk.stdout_raw)
  File.write("job.json", JSON.generate(job.reference(after: chunk.next)))
end
done = job.wait
puts "#{done.state}, exit code #{done.exit_code}"
```

A reference is `{"sandbox": "...", "job": "...", "after": "..."}`. It holds no
key and no address. `after` is the `next` of the last output you have used, so
`stream` begins with what is new. Without it, or with `null` or `""`, `stream`
begins at the start. `job.wait` has all the output either way.

Use `stdout_raw` when another program goes on: a part can end in the middle of a
character, and `stdout` keeps that piece for the next part of the same stream.
A part with `truncated` says that output is missing there or before it, and it
can be empty. Output never comes twice. [reconnect.rb](examples/reconnect.rb)
is a whole program that you can stop at any time and run again. It saves an ID
before it uses it as the sandbox's name and the command's `idempotency_key`, so
it never starts a second one of either.

`reconnect` reads only the command, so its key needs just the `result`
permission, which covers the output too. Input and `job.cancel` need `exec`. The
job has the ID of its sandbox as `job.sandbox_id`, and `job.sandbox` raises.
When you need the sandbox itself, read it with `api.get(job.sandbox_id)`, which
needs `status`.

A command that takes [open input](#send-input-while-a-command-runs) can go on,
too.

**If you have lost the reference**, `box.jobs` finds a command of a sandbox
again. It never runs one:

```ruby
box.jobs.list.first(5).each { |found| puts "#{found.submitted_at} #{found.id}" }

job = box.jobs.get(id, after: cursor)
job.stream { |chunk| print chunk.stdout } # What came after the cursor.
done = job.wait
```

`list` gives the sandbox's commands, newest first, also while it is stopped or
paused. It is an Enumerator that reads the next page only when you need it.
A submission can appear in the list even if the sandbox was too busy to run it.
`expired` is true for a command that is so old that its output is no longer kept.
`after` is the `next` of the last output that you have used, and can be left out.
A project key needs `logs` for `list` and `result` for `get`.

With `wait: false` you get a sandbox or a command as soon as Heaven has
accepted it, and `api.get_run(box.run).wait` goes on waiting for the sandbox. It
is then up to you to delete it.

Find sandboxes with `api.get("web")` or `api.list(state: "running", labels: { team: "web" })`.
`list` reads every page.

## Clean up

`with_sandbox` deletes its sandbox for you. For one that you keep, call
`box.delete`, or set `stop_after_seconds` so that it stops by itself if your
program dies. Label what a program creates, and it can clean up after itself:

```ruby
api.list(labels: { job: "nightly" }).each(&:delete)
```

## Errors and retries

When Heaven is busy or restarting, or when the connection is lost, the SDK
sends the request again up to three times. So it does when a proxy
answers for Heaven with a page of its own, such as a 500 or a 520 to
530. It waits a little longer each
time, and at least as long as Heaven asks for. No repeat is done twice:
changes carry an idempotency key, and a cancel, a copy and command input go by
their own IDs and offsets instead. Set `max_retries` to change the
number. A wait, a stream or a copy that has begun goes on for up to 5 minutes
without an answer, within its `timeout`, with the same sandbox or command.
`create` and `fork` delete a new sandbox only when the wait for it ends without
a result, and the error names its run. `get_or_create` never deletes one.

A client keeps up to 16 connections open between calls, each for up to 90
seconds without use, and several threads can share it. A kept connection that
breaks before its answer is replaced, and the request goes again at once with
the same key. After `fork`, a child process opens its own. `client.close`
closes them.

A `Heaven::Error` has a `code` to branch on and a `message` to show. When
`error.outcome_unknown?` is true, the change may have been made although no
answer says so. This can be with any `code`: Heaven can accept a change and
still answer `unavailable`, or refuse a request that was sent before, by this
call or an earlier one. It is false for a read and for a request that was never
sent.

**Send the same change again**, with the same options and
`error.idempotency_key`, to find out:

```ruby
key = Heaven.new_idempotency_key
begin
  box.fs.rename("/work/a", "/work/b", idempotency_key: key)
rescue Heaven::Error => e
  raise unless e.outcome_unknown?

  sleep 60
  box.fs.rename("/work/a", "/work/b", idempotency_key: key) # Never made twice.
end
```

After an `exec`, `error.job` is the ID that the command has if it started. The
same `exec` with that key never runs it twice.

A copy and a `box.fs.write` of more than 1 MiB have no key. If one fails while
the sandbox puts it in place, `outcome_unknown?` is true with any `code`. Look at
the path before you send it again.

**A key belongs to one change.** Use a new one for every other change, and never
the same one in two programs at once. `create` and `fork` with a key that was
used before answer the same sandbox. If it has run since, they never delete it.
But if it is still waiting for its first start when one of the programs gives
up, it is deleted for the other one too. To share a sandbox, use
`get_or_create`.

**Only the code `outcome_unknown` is different.** The sandbox itself does not know
then whether it made the change, and the same key only gets this answer again.
Look at the path first, and never just send the change with a new key.

`retry_after_seconds` is set when nothing is wrong with the request and Heaven
was still too busy after the last try.

| Code | What it means |
| --- | --- |
| `insufficient_credit` | The workspace needs more credit. `missing_micros` says how much, in millionths of a US dollar. |
| `permission_missing` | The key lacks `permission`. |
| `wrong_state` | The sandbox is in `state`, which rules this out. |
| `memory_saved` | The sandbox is paused with its programs. Resume it, or start it with `discard_memory`. |
| `not_found` | Nothing in the project has this name or ID. |
| `name_taken` | Another sandbox or snapshot has this name. `get_or_create` returns the sandbox instead. |
| `idempotency_key_reused` | The key was used for a different change. Nothing was done. Use a new one. |
| `sandbox_outdated` | The sandbox has run since before this feature. Stop and start it. |
| `stdin_closed` | The command takes no more input. It ended, closed its input or was started without `stdin_open`. How much of the last write arrived is not known. |
| `stdin_offset` | The command may have input that you have not seen. Say with `at` where yours begins. Nothing was sent. |
| `stdin_conflict` | The last `write_stdin` is still in doubt, so call it with the same bytes first. Or the command has other input than this program sent, because another one writes to it. |
| `file_refused` | The file or folder could not be read, copied or changed. The message says why. |
| `path_not_found` | `box.fs` found nothing at this path, or the folder for a new one is missing. |
| `outcome_unknown` | The sandbox did not confirm a change of `box.fs`, so it may have been made. Look at the path before you make it again. |
| `too_large` | `write_file` carries up to 1 MiB. Write a larger file with `box.fs.write`. |
| `no_answer` | No usable answer came back. If `outcome_unknown?` is true, send the change again with the same `idempotency_key` to find out. |
| `unavailable` | Heaven could not answer, for example during a release. It may have accepted a change before that, so treat it as `no_answer`. |
| `sandbox_failed` | The sandbox ended in another state than you asked for. `handle` is the sandbox. |
| `job_failed` | The command has no exit code, for example because the sandbox stopped. `handle` is the command. |
| `cleanup_failed` | A new sandbox did not start and could not be deleted. Delete it yourself. |

See [all codes](https://heaven.dev/docs/reference/retries). A wait that takes
too long raises `Heaven::SandboxTimeout`, and `error.handle.wait` goes on waiting.
`error.handle.reason` says what a start waits for, such as `waiting_for_capacity`.

## More

- `box.snapshot("base")` names the disk of a stopped or paused sandbox,
  including any credentials on it. `api.create(snapshot: "base")` starts from it.
- `box.preview(3000)` gets a private web address for a port. Its `url` is for a
  browser. A program opens its `origin` with a project key that has the `preview`
  permission in the header `Heaven-Api-Key`.
- `stop_after_seconds` sets an end time, and `idle_timeout_seconds` changes
  [when an unused sandbox pauses](https://heaven.dev/docs/sandboxes#idle).
- `outbound: "off"` or `outbound: "domains:github.com"` limits
  [what the sandbox can reach](https://heaven.dev/docs/sandboxes#outbound).
- `budget_micros` caps [what one sandbox may cost](https://heaven.dev/docs/spending#sandbox-cap).

## Upgrade from 0.7

| 0.7 | 0.10 |
| --- | --- |
| `seconds` | `stop_after_seconds` |
| `idle_seconds`, `on_idle` | `idle_timeout_seconds` |
| `request_id`, `new_request_id` | `idempotency_key`, `new_idempotency_key` |
| `connect(id)`, `ticket(ticket)` | `get(id)`, `get_run(run)` |
| `suspend`, `destroy` | `pause`, `delete` |
| `fork(name: "copy")` | `fork("copy")` |
| `box.phase`, `persistence`, `pending` | `box.state` |
| `box.ticket` | `box.run` |
| `box.status["checkpoint"]` | Not needed. The save is ready once the stop or pause returns |
| `job.job`, `job.text`, `job.output` | `job.id`, `job.stdout` and `job.stderr`, `job.stdout_raw` and `job.stderr_raw` |
| `job.pending` | `job.state == "running"` |
| `logs(job, offset: 5)` | `logs(job, after: earlier.next)` |
| `NotFoundError`, `ConflictError` and the other classes | `Heaven::Error` with a `code` |
| `error.kind`, `retry_after`, `operation_id` | `error.code`, `retry_after_seconds`, `run` or `job` |
| `client.request(...).data` | `client.request(...)` |
| `preview(port, expires_in: 60)` | `preview(port, expires_in_seconds: 60)` |
| `wallet["available"]` and other amounts | `wallet["available_micros"]` |
| `quote`, `extend_storage` | Removed. Storage is free and never expires. |

Times are RFC 3339 text. `create` deletes a sandbox that does not start in
time, and `exec` waits until the command ends.
