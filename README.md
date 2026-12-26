# Heaven Ruby SDK

Create Linux sandboxes and run commands in them from Ruby.

## Install

```sh
gem install heaven-sdk
```

Or add `gem "heaven-sdk"` to your Gemfile. Use Ruby 3.2 or newer.

## Sign in

On your computer, the SDK uses the CLI's sign-in and the project you chose
with `hvn project use`. [Install the CLI](https://heaven.dev/docs/cli#install)
and sign in once:

```sh
hvn auth login
```

In an app, a CI job or on a server, set `HEAVEN_API_KEY` to a
[project key](https://heaven.dev/docs/keys#create). The first program needs the
permissions `create`, `status`, `exec`, `result` and `delete`.

## Run a command

```ruby
require "heaven"

api = Heaven::Client.new.sandboxes
api.with_sandbox(stop_after_seconds: 300) do |box|
  job = box.exec("uname -s")
  raise job.stderr unless job.exit_code.zero?

  print job.stdout
end
```

It creates a sandbox, runs `uname -s` in it, prints `Linux` and deletes the
sandbox when the block ends, also when your code fails. It costs less than a
cent.

If the delete fails, you get an error and the sandbox can still be there. A
program that is killed deletes nothing. The end time limits what that costs:
Heaven stops the sandbox 5 minutes after it started. Its files stay, for free,
until you delete it.

## Read the result

```ruby
job = box.exec("npm test", cwd: "/work/app", env: { "CI" => "1" },
                           on_stdout: ->(text) { print text })
raise job.stderr unless job.state == "finished" && job.exit_code.zero?
```

`exec` runs a line of bash as root and waits until it ends. A command that
fails still returns a result. It succeeded when its `state` is `finished` and
its exit code is 0.

To pass text that you didn't write, such as a file name, give each argument to
`exec_argv`. Bash runs none of it:

```ruby
box.exec_argv(["grep", "-rnF", "--", text, "/work/app"])
```

## Come back to a command

```ruby
box = api.create(stop_after_seconds: 3600)
job = box.exec("npm test", wait: false)
puts "#{box.id} #{job.id}"
```

With `wait: false`, `exec` returns once the command has started. The command
and its sandbox go on when your program ends. Another program finds them by
their IDs:

```ruby
box = api.get(sandbox_id)
job = box.jobs.get(job_id).wait
print job.stdout
box.delete
```

`job.cancel` ends a command and everything it started.

## Read and write files

```ruby
box.fs.write("/work/app/config.json", JSON.generate(config))
data = box.fs.read("/work/app/config.json") # A binary String.
box.fs.copy_from_local("./app", "/work/app")
box.fs.copy_to_local("/work/app/dist", "./dist")
```

A key needs the `files` permission. `write` replaces the whole file, and its
folder must exist. The copies take a file or a whole folder of any size.

## Pause, stop and resume

```ruby
box = box.pause # Keeps memory, programs and files.
box = box.resume
box = box.stop # Keeps the files.
box = box.start
box.delete # Removes the files too.
```

Each call returns the sandbox in its new state. A paused or stopped sandbox
costs nothing. To pause it after an hour without use, call
`box.update(idle_timeout_seconds: 3600)`.

## Open a preview

```ruby
web = box.preview(3000)
puts web["url"]
```

`web["url"]` opens the app on port 3000 in a browser, for people in the
project. A program opens `web["origin"]` with a project key that has the
`preview` permission, in the header `Heaven-Api-Key`.

## Errors

```ruby
begin
  api.create("worker")
rescue Heaven::Error => e
  raise unless e.code == "insufficient_credit"

  warn e.message
end
```

An error from Heaven has a `code` to branch on and a `message` to show. The SDK
sends a request again up to five times when Heaven is busy or the connection
is lost. A call that failed can still have made its change. Then
`e.outcome_unknown?` is true, and the same call with `e.idempotency_key` gets
what became of the first one. See [retries](https://heaven.dev/docs/reference/retries#retry).

The [SDK guide](https://heaven.dev/docs/sdks) has the rest.
