# Heaven Ruby SDK

Fast, reliable, and cheap sandboxes for coding agents.

Run tests in a Linux VM from Ruby. Disconnect while a job runs,
retrieve its output by ID and [save the sandbox](https://heaven.dev/docs/saves) for later.

[Quickstart](https://heaven.dev/docs/getting-started) | [Ruby guide](https://heaven.dev/docs/sdks#ruby) | [Prices](https://heaven.dev/docs/spending#prices)

## Installation

Use Ruby 3.2 or newer. Run `gem install heaven-sdk` or add `gem "heaven-sdk"` to your Gemfile.
The SDK uses only the standard library.

## Project sandboxes

For local development, [install the CLI](https://heaven.dev/docs/cli#install)
and run `hvn auth login` once. The SDK uses your selected project.
After `hvn project use`, restart your program.

For apps and CI, set `HEAVEN_API_KEY` to a [project key](https://heaven.dev/docs/keys#permissions)
with `create`, `status`, `exec`, `result` and `destroy`. A key takes precedence
over your CLI sign-in. For another deployment, also set `HEAVEN_DOMAIN` to
its API hostname.

This [example](https://github.com/heavendotdev/sdk-ruby/blob/main/examples/quickstart.rb)
creates a sandbox with a 60-second running limit. It starts `uname -s`,
looks up the result by job ID, prints `Linux` and requests deletion on exit.

```ruby
require "heaven"

api = Heaven::Client.new.sandboxes
api.with_sandbox(seconds: 60) do |box|
  job = box.exec("uname -s", wait: false)
  result = box.result(job.job).wait
  raise result.text unless result.exit_code.zero?
  print result.text
end
```

Use `Thread.new { box.exec("pwd") }` and read the thread's `value` to run concurrently. For detached work save the ticket from `api.create(wait: false)` and call `api.ticket(ticket).wait` later. A `Heaven::SandboxTimeout` exposes the last `handle`.

Check the current project and allowed actions with `api.project`. For a suspended sandbox, `box.storage` returns the storage record. Storage is free for paused sandboxes, stopped sandboxes and named snapshots. None of them expire. We’ll email you at least 30 days before introducing storage charges or retention limits.

### Fork a stopped sandbox

Use `child = stopped.fork` on the handle returned by stop. The new sandbox
has its own disk, identity and bill. The parent stays stopped. The disk
copy includes saved credentials. Grant `fork` and `create`, plus `status`
to wait for the child.

### Stop, suspend and delete

`stop` keeps the sandbox's files and works on the default size. `start`
brings it back. `suspend` saves memory for non-nested sandboxes.
`resume` brings the processes back.

```ruby
saved = api.create(size: "small", seconds: 600)
saved.suspend                # waits for persistence "memory"
saved.resume(size: "small", seconds: 600)   # waits for phase "running"
saved.delete                 # waits for outcome "destroyed"

box = api.create(seconds: 600)
box.stop                     # waits for persistence "files"
box.start
box.delete
```

Start and resume keep the original size, nesting mode and template version.
For a prepared template, take `size`, `nested`, the template ID and its digest
from the same project offer in `hvn sandbox templates --json`.

```ruby
api.create(size: size, nested: nested, template: id, template_digest: digest)
```

A finished stop or suspend reports phase `closed`, outcome `suspended`
and its `persistence`. The wait requires `files` after `stop` and
`memory` after `suspend`. Memory is kept only when the server reports
`memory`. A missing or different persistence raises
`Heaven::SandboxFailed` and nothing falls back to disk. The error's
`handle` is the last snapshot, `operation_id` is the ticket and `body`
is the status as sent. `start` and `resume` require phase `running`, and
`delete` requires outcome `destroyed`, or they raise the same error.
`destroy` is the same as `delete`. `api.connect(id)` reports phase
`suspended` and the `persistence` of a stopped or suspended sandbox.

| Method | Request |
| --- | --- |
| `api.create(name, size:, seconds:)` | `POST /v1/sandboxes` |
| `api.list` | `GET /v1/sandboxes` |
| `api.connect(name_or_id)` | `GET /v1/sandboxes/ID` |
| `api.ticket(ticket)`, `box.wait` | `GET /v1/sandbox-tickets/TICKET` |
| `box.cancel` | `POST /v1/sandbox-tickets/TICKET/cancel` |
| `box.stop`, `box.suspend` | `POST /v1/sandboxes/ID/stop`, `.../suspend` |
| `box.start(size:, seconds:)`, `box.resume(size:, seconds:)` | `POST /v1/sandboxes/ID/start`, `.../resume` |
| `box.delete`, `box.destroy` | `DELETE /v1/sandboxes/ID` |
| `box.exec(command)`, `box.result(job)`, `box.logs(job, offset:)` | `POST .../exec`, `GET .../jobs/JOB`, `GET .../jobs/JOB/logs` |
| `box.read_file(path)`, `box.write_file(path, bytes)` | `GET` and `POST .../files?path=PATH` |
| `box.preview(port)`, `box.previews`, `box.withdraw(name, revision)` | `POST .../previews`, `GET .../previews`, `POST .../previews/withdraw` |
| `box.storage(save:)`, `box.quote(seconds)`, `box.extend_storage(quote)` | `GET .../storage`, `POST .../storage/quote`, `POST .../storage/extend` |

Names, IDs, tickets and job IDs are 1 to 64 ASCII letters, digits,
dashes or underscores. Anything else raises `ArgumentError` before a
request is sent. Each change carries an `Idempotency-Key`, `delete`
included. Pass `request_id:` to repeat exactly the same change. The SDK
repeats a change only on its own route with its own key, and a wait
only reads its ticket.

### Detached changes and timeouts

Every lifecycle method takes `wait: false`, `timeout:` and
`request_id:`. With `wait: false` it returns the accepted handle, and
`handle.wait` later applies the same check. So does the `handle` of a
`Heaven::SandboxTimeout`. `api.ticket(ticket).wait` reads a saved ticket
without a check, so compare `phase`, `status["outcome"]` and
`persistence` yourself.

### Resume an interrupted wait

When a status read fails after acceptance, `Heaven::Error#operation_id` holds the
lifecycle ticket or command job ID. Reconnect with `api.ticket(ticket).wait`
for a lifecycle change or `box.result(job).wait` for a job.
After reconnecting to a start ticket, check that `box.phase` is
`running`. A cancelled start also ends the wait.

If you lost the first response before getting a ticket or job ID, retry
only with the original request ID and identical fields. A new ID can
start new work.

A timeout only stops the local wait. If creation times out before the
cleanup block starts, reconnect by ticket. You can cancel queued work
with `cancel` or delete the sandbox if it started. Once
entered, the block deletes its sandbox on exit even if a command times
out. To keep work across disconnects, create the sandbox outside that
block and save its stable ID and ticket.

List entries expose the RFC 3339 creation time in `box.created_at`, or
`nil` when absent. The single-call file methods support up to 1 MiB. Read logs from
the next byte offset while pending. Web previews are private by default.
Only share an expiring link or make a preview public when intended.

Use `box.transfer` for [resumable transfers](https://heaven.dev/docs/files#resumable) under `/work`.
Keep the ticket returned by `start`. Send up to 512 KiB of bytes per chunk
and verify the whole file with a SHA-256 digest at `commit`.

### Limit outbound access

Use `outbound: "off"` at creation to disable outbound access.
The setting survives a restart or resume. See [outbound access](https://heaven.dev/docs/sandboxes#outbound).

### Limit spending

To [pause after five quiet minutes](https://heaven.dev/docs/sandboxes#idle), pass `idle_seconds: 300, on_idle: "memory"` at creation. Use the files mode with nested VMs.

Use `budget_micros` at creation to [cap lifetime sandbox compute](https://heaven.dev/docs/spending#sandbox-cap) in US microdollars. Each run must fit the remaining amount.

## Legacy Computers

[Export your work](https://pools.heaven.dev/docs/snapshots#export) before
Computers and pools close at the end of December 23, 2026 UTC.
See [Moving from Heaven Computers](https://heaven.dev/docs/pools).

For legacy requests only, set `HEAVEN_DOMAIN=pools.heaven.dev` and provide
your existing Computer API key through `HEAVEN_API_KEY` in the same process.
Keep these settings separate from sandbox clients. Never send a project
key to the legacy service.

```ruby
require "heaven"

client = Heaven::Client.new

created = client.computers.create("blog", pool: "web")
op = client.operations.wait(created, timeout: 600)
if op.complete?
  run = client.exec("blog", "uname -a")
  puts run.exit_code, run.text
end

client.computers.each(pool: "web", states: ["failed"]) { |c| puts "#{c.name}: #{c.state_message}" }

client.computers.delete("blog")
```

| Method | Request | Answers |
| --- | --- | --- |
| `computers.list(pool:, tag:, pattern:, states:, shared:, organization:, limit:, after:)` | `GET /v1/computer/` | `ComputerPage`: `computers`, `total` and `next` |
| `computers.each(page_size: 100, **filters)` | the same, page by page | each `Computer` (an Enumerator without a block) |
| `computers.get(name_or_id)` | `GET /v1/computer/?computer=NAME` | `ComputerDetails`, with its latest `operations` |
| `computers.create(name, pool:, request_id:, **fields)` | `POST /v1/computer/create` | `Accepted`: `operation`, `request_id`, `name`, `ssh_dest`, `url` |
| `computers.create_and_wait(name, timeout: 600, **)` | create, then wait | `[accepted, operation]`, or raises (below) |
| `computers.delete(*names_or_ids, request_id:)` | `POST /v1/computer/delete` | `DeleteResult`: one `Removal` per Computer |
| `operations.get(id)`, `operations.wait(id, timeout: 600)` | `GET /v1/operation/` | `Operation` or `OperationGroup` |
| `exec(computer, command, stdin:, timeout:)` | `POST /v1/computer/exec` | `ExecResult`: `output` (bytes), `exit_code`, `text`, `success?` |
| `exec_stream(computer, command, stdin:, out:, err:, timeout:) { \|stream, data\| }` | the same, `Accept: application/x-ndjson` | the exit status, an Integer |
| `upload(computer, path, string_or_io, mode:)`, `upload_file(computer, local_path, path, mode:)` | `POST /v1/computer/exec?upload=PATH`, the file as the body | `Upload`: `path`, `bytes` |
| `download(computer, path, io)`, `download_file(computer, path, local_path)` | `GET /v1/computer/exec?download=PATH` | the bytes written |
| `command(name, fields, request_id:)` | the command's route in the catalog | `Response`: `data`, `status`, `heaven_request_id`, `exit_status` |
| `request(method, path, query:, body:, request_id:)` | the path given | `Response` |

Each typed answer keeps the whole decoded `data` in `raw`, so a field
Heaven adds is there before the SDK names it; every field is described
in [OpenAPI specification](https://pools.heaven.dev/docs/openapi.json). `create` makes one
Computer. For `count`, `names` or `dry_run`, and every other command, use
`command` with the fields as the [command
reference](https://pools.heaven.dev/docs/reference/commands) names them:

```ruby
client.command("pool rename", { pool: "web", name: "www" })
client.command("restart", { computers: ["a", "b"] })
client.command("pool view", { pool: "web" }).data
```

`command` reads the catalog (`GET /v1/command/`) once, as the `heaven`
program does, and sends each command, or its alias, to its route. A
command added to Heaven works without a new SDK release.

#### Waiting

`operations.wait` asks Heaven to wait (`wait=true`, at most 10 minutes
a request) and answers the operation when it finishes. When the time is
up, Heaven answers 503 `unknown` naming the operation, or, for a group,
naming none: the wait ended, not the work. `wait` then reads the
operation once by ID, without waiting, and answers it as it is, still
`accepted` (`done?` false); waiting again picks it up. It waits again by
itself only when `timeout` is longer than one request's 10 minutes. An
`unknown` naming another operation, an answer lost or not Heaven's, and
any other refusal are raised: it never guesses an outcome, and reading an
operation never repeats the change.

`create_and_wait` raises `Heaven::OperationFailedError` when the create
ended `failed` or `superseded`, and `Heaven::WaitTimeoutError` when it
was still `accepted` at the deadline. Both carry the `operation` and the
create's `request_id`.

#### Running commands

`exec` runs one command line, as `ssh NAME CMD` does, within 30 seconds
and 1 MiB of output. `output` is the combined output as bytes (`""` for a
silent command, whose `output` Heaven sends as null), and `exit_code` is
the command's status. A non-zero exit is the answer, not an error. `stdin`
up to 1 MiB goes in the JSON body; more is sent as the request body.
`exec_stream` runs one for up to an hour with its output as it is
written; a job that must outlast the connection starts itself in the
background (`nohup CMD >LOG 2>&1 &`) and is checked with another `exec`.

#### Streamed commands

```ruby
status = client.exec_stream("blog", "make test") do |stream, data|
  (stream == :stderr ? $stderr : $stdout).write(data) # stream is :stdout or :stderr
end
puts "exit #{status}"

status = client.exec_stream("blog", "make test") # without a block: to $stdout and $stderr, as system does
```

- `data` is the bytes as written (a binary String), not whole lines.
  Without a block, they go to `out:` and `err:` (anything with `write`;
  `$stdout` and `$stderr` unless given, `nil` to drop them). The answer is
  the exit status; a non-zero one is the answer, not an error.
- A refusal before the command starts (a missing or paused Computer, a key
  without `exec`, a busy host) raises the usual `Heaven::Error` subclass.
- Once output has begun, a stream that ends without an exit status raises
  `Heaven::ExecStreamError`, an `UnknownOutcomeError`. `from_heaven?` is
  true for the lobby's own error line, whose message says what happened,
  and false for a connection cut, a line that can't be read, or the
  timeout. The command may have run: check inside the Computer before
  running it again.
- It is sent once and never again, and output already given is not given
  again.
- `break`, or an exception, in the block ends the request, which stops the
  command; the exception comes through as it was raised.
- `timeout:` bounds the whole stream (`STREAM_TIMEOUT`, 61 minutes: the
  lobby stops a streamed command after an hour, and the minute more lets
  its last line arrive), apart from the client's `timeout`.

#### Files

```ruby
client.upload_file("blog", "site.tar", "/srv/site.tar", mode: 0o644)
client.upload("blog", "/etc/app.conf", "port = 8080\n")
client.download_file("blog", "/var/log/app.log", "app.log")
client.download("blog", "/var/log/app.log", $stdout)
```

Files move as `scp` moves them, as the user a command runs as, and need
what `exec` needs: the `exec` command and a running Computer. They
stream, so a file of any size takes the same memory.

- **Upload.** The source is a String of bytes or an IO (anything with
  `read`) read to its end; `upload_file` reads a local file. Heaven writes
  beside the old file and renames over it once the bytes are whole, so a
  refused or broken upload leaves the old file as it was. `mode` (`0o644`
  or `"0644"`) sets the permissions; without it a file already there
  keeps its own. Heaven can refuse before a byte is sent (`Expect:
  100-continue`), which leaves a pipe unread.
- **Sending an upload again** is harmless, so one that broke is sent again
  from the start of a source that has one: a String, a file, or an IO
  that seeks back to where it stood. A pipe or socket is read once. Its
  answer lost after it was sent whole is `UnknownOutcomeError` (read the
  file to see whether it changed); broken before then, it is
  `UnavailableError`, and the file is unchanged.
- **Download.** A missing or unreadable file is refused (`NotFoundError`,
  `DeniedError`) before any byte. `download_file` writes beside the local
  file and renames over it once whole, keeping a replaced file's
  permissions, so a refusal or a download cut short leaves a file already
  there as it was; one cut short starts over. `download` writes to the IO
  as bytes arrive: one cut short raises `Heaven::DownloadCutError` (an
  `UnavailableError`) whose `bytes` is how many the IO got, and the IO
  keeps them. It is sent again by itself only while nothing was written.

### Errors

A refusal raises one subclass of `Heaven::Error` per
[kind](https://pools.heaven.dev/docs/reference/errors):
`InvalidError`, `UnauthenticatedError`, `DeniedError`,
`PaymentRequiredError`, `NotFoundError`, `ConflictError`,
`OverCapacityError`, `BusyError`,
`RateLimitedError`, `UnavailableError` and `UnknownOutcomeError`; a kind
this version doesn't know is a plain `Heaven::Error` with that `kind`.
Each keeps every field Heaven sent: `kind`, `message`, `status`,
`request_id`, `operation_id`, `url` (the page that pays, for
`payment_required`), `action` (`command` and `line`, the command the
message suggests), `retry_after`, `heaven_request_id` (quote it to
support) and `body`, the `error` object as sent.

```ruby
begin
  client.command("pool start", { pool: "web" })
rescue Heaven::PaymentRequiredError => e
  puts "Pay at #{e.url}"
rescue Heaven::Error => e
  puts "#{e.kind}: #{e.message}"
  puts "Run: #{e.action.line}" if e.action
end
```

A delete that some Computers refuse is not raised: each refused one's
`error` is in `result.failed`. A name or ID that matches none of your
Computers refuses the whole delete (`NotFoundError`), and none is deleted. A redirect raises `Heaven::RedirectError`.
Bad arguments (an unknown command, a malformed request ID, a path off the
origin) raise `ArgumentError` before anything is sent.

### Request IDs and retries

A change that takes a request ID (`create`, `delete`, `restart`, the
snapshot changes and purchases: [HTTP API guide](https://pools.heaven.dev/docs/reference/retries))
always carries one as its `Idempotency-Key`: yours, or one the SDK makes,
which the answer and any error carry. A request ID is 1 to 128 visible
ASCII characters. Sending the change again with the same ID answers the
first attempt and never makes a second Computer, operation or purchase.

```ruby
rid = Heaven.new_request_id # before the first attempt
begin
  created = client.computers.create("blog", pool: "web", request_id: rid)
rescue Heaven::UnknownOutcomeError
  created = client.computers.create("blog", pool: "web", request_id: rid) # the same create
end
```

The SDK sends a request again by itself up to `max_retries` (2) more
times, waiting `retry_after` (the body's, or `Retry-After`) or backing off
from half a second. A `retry_after` over `max_retry_wait` (30 s) is
raised at once.

| Request | Sent again after |
| --- | --- |
| A read, or a change with a request ID | a lost connection, a timeout, an answer that isn't Heaven's (a proxy's 429 or 5xx, or one cut short), or Heaven's `busy`, `rate_limited`, `unavailable` or `unknown` |
| Any other change, `exec` included | a connection never made, or Heaven's own `busy`, `rate_limited` or `unavailable`, which say nothing changed |

A change without a request ID whose answer is lost, cut short or not
Heaven's raises `UnknownOutcomeError` and is never sent again. A command
in `exec` may have run, so check inside the Computer before repeating it.

### Timeouts

`Heaven::Client.new(timeout: 60, open_timeout: 10)`: 10 seconds to
connect (TLS included) and 60 to answer, which covers Heaven's 30 seconds
for a change or an `exec`. `exec(..., timeout:)` and `command(...,
timeout:)` change it for one call; `operations.wait` gives each request
its wait plus 30 seconds. A timeout before the answer is a lost answer
(above): a read is sent again, a change without a request ID is
`UnknownOutcomeError`.

### The credential

- The key goes only to the client's origin, over HTTPS. `http://` is
  refused except to a loopback address (tests), which never goes through
  a proxy; HTTPS honors `https_proxy`, which carries it encrypted.
- Redirects are never followed, so neither the key nor a change's body
  goes anywhere else.
- `request` takes only a path on that origin. A path with its own host,
  query, fragment, `@` or `..` is refused.
- `inspect` and `to_s` show the origin, never the key.

### Not in this version

- Resuming a streamed `exec` whose stream was cut.
- `export`, a Computer's whole disk.
- Live reads (`/v1/events`) and the operation stream.
- Typed methods beyond Computers, operations and `exec`; `command`
  reaches the rest, answering the decoded `data`.
- Connection reuse: each request opens its own connection.

## Tests

```sh
sdk/ruby/script/check.sh     # RUBY=/path/to/ruby to choose one
```

It runs the tests against this checkout, builds the gem, installs it into
an empty gem directory, runs the tests again against the installed gem,
then runs a consumer program and the example from a directory outside
the repository with only the installed gem. Everything runs against a
stand-in lobby on a loopback port with a dummy key; nothing reaches
Heaven.

The stand-in answers what the lobby answered for the docs
(`web/apps/docs/generated/responses.json`), read from this repository,
not copied. A test fails when a typed method's route or request ID
differs from the catalog's (`tests/api_routes.json`,
`internal/commandinput/request_id_commands.json`), or when
`docs/COMMANDS.md` documents a kind with no class.
