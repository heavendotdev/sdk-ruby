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

On your own computer, [install the CLI](https://heaven.dev/docs/cli#install)
and run `hvn auth login` once. The SDK uses the project you selected.
After `hvn project use`, restart your program.

For apps and CI, set `HEAVEN_API_KEY` to a [project key](https://heaven.dev/docs/keys#permissions)
with `create`, `status`, `exec`, `result` and `delete`. A key takes precedence
over your CLI sign-in. For another deployment, also set `HEAVEN_DOMAIN`.

```ruby
require "heaven"

api = Heaven::Client.new.sandboxes
api.with_sandbox do |box|
  job = box.exec("uname -s")
  raise job.stderr unless job.exit_code.zero?

  print job.stdout
end
```

`with_sandbox` always deletes its sandbox, also when the sandbox does not
start in time or your block raises.

`exec` waits until the command ends, however long it takes. A command that
exits with an error is a normal result, so check `exit_code`. `timeout`
ends only the wait. The command keeps running.

## Keep a sandbox

`create` waits up to 5 minutes for the sandbox to run. If it does not start
in time, `create` deletes it and raises, so nothing can start later and
cost money unnoticed. Set `timeout`, in seconds, to wait for longer.

```ruby
box = api.create("web", labels: { team: "web" })
box = box.pause # Keeps memory, programs and files.
box = box.resume
box = box.stop # Keeps the files.
copy = box.fork("web-copy")
[box, copy].each(&:delete)
```

`box.state` is `queued`, `starting`, `running`, `pausing`, `stopping`,
`deleting`, `paused`, `stopped`, `deleted` or `failed`. When it is not what
you asked for, `box.reason` has a `code` and a `message`. `box.status` is the
whole answer of the API, including the price and the times. Storage is free.

A nested sandbox can only stop, because its memory cannot be saved.

A sandbox runs until you stop or pause it. You can have it pause when nothing
uses it, or set an end time. Both can change at any time:

```ruby
box.update(idle_timeout_seconds: 3600) # Pause it after an hour without use. 0 is never.
box.update(stop_after_seconds: 7200) # Stop it 2 hours after it started. 0 is never.
```

A paused sandbox can also start from its files alone. Its programs are lost:
`box.start(discard_memory: true)`.

## Go on after a restart

Pass `wait: false` to get the sandbox or command as soon as Heaven has
accepted it. Save its ID, and read it again later:

```ruby
box = api.create(wait: false)
box = api.get_run(box.run).wait

job = box.exec("bundle exec rake", wait: false)
box.result(job.id).stream { |chunk| print chunk.stdout }
```

With `wait: false` it is up to you to delete the sandbox.

Find sandboxes with `api.get("web")` or `api.list(state: "running", labels: { team: "web" })`.

## Errors and retries

When Heaven is busy or restarting, or when the connection is lost, the SDK
sends the request again up to three times. It waits a little longer each
time, and at least as long as Heaven asks for. Every change carries an
idempotency key, so it is never done twice. Set `max_retries` to change the
number.

A `Heaven::Error` has a `code` to branch on and a `message` to show.

| Code | What it means |
| --- | --- |
| `insufficient_credit` | The workspace needs more credit. `missing_micros` says how much, in millionths of a US dollar. |
| `permission_missing` | The key lacks `permission`. |
| `wrong_state` | The sandbox is in `state`, which rules this out. |
| `no_answer` | No usable answer came back. A change may have been made. Send it again with the same `idempotency_key` to find out. |
| `sandbox_failed` | The sandbox ended in another state than you asked for. `handle` is the sandbox. |
| `job_failed` | The command has no exit code, for example because the sandbox stopped. |
| `cleanup_failed` | A new sandbox did not start and could not be deleted. Delete it yourself. |

See [all codes](https://heaven.dev/docs/reference/retries). A wait that takes
too long raises `Heaven::SandboxTimeout`, and `error.handle.wait` goes on waiting.

## More

- `box.read_file` and `box.write_file` carry up to 1 MiB. `box.transfer` sends
  [larger files](https://heaven.dev/docs/files#resumable) in steps.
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
| `box.status["checkpoint"]` | `box.status["protected"]` |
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
