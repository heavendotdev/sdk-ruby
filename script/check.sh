#!/usr/bin/env bash
# Tests the Ruby SDK, then builds the gem, installs it into an empty gem
# directory and runs it from outside the repository: the tests again
# against the installed gem, a consumer program, and the example against
# a loopback stand-in. No key, no network beyond loopback.
#
#   sdk/ruby/script/check.sh            # with the ruby on PATH
#   RUBY=/path/to/ruby sdk/ruby/script/check.sh
set -euo pipefail
cd "$(dirname "$0")/.."
RUBY=${RUBY:-ruby}
"$RUBY" -v

echo "== tests against this checkout"
for t in test/*_test.rb; do "$RUBY" -w -Itest "$t"; done

work=$(mktemp -d "${TMPDIR:-/tmp}/heaven-ruby-sdk.XXXXXX")
trap 'rm -rf "$work"' EXIT

echo "== build and install"
"$RUBY" -S gem build heaven-sdk.gemspec --output "$work/heaven-sdk.gem"
"$RUBY" -S gem install --local --no-document --install-dir "$work/gems" "$work/heaven-sdk.gem"
default_gems=$("$RUBY" -e 'print Gem.path.join(":")')
export GEM_PATH="$work/gems:$default_gems"

echo "== tests against the installed gem"
for t in test/*_test.rb; do HEAVEN_SDK_INSTALLED=1 "$RUBY" -w -Itest "$t"; done

echo "== a consumer outside the repository"
mkdir "$work/app"
cp test/consumer/consumer_test.rb test/fake_heaven.rb examples/legacy_computers.rb "$work/app/"
(cd "$work/app" && "$RUBY" -w consumer_test.rb "$work/app/legacy_computers.rb")

# Bundler hides undeclared gems, including base64 since Ruby 3.4.
echo "== load the installed gem with Bundler"
echo 'gem "heaven-sdk", path: Dir["../gems/gems/heaven-sdk-*"].fetch(0)' >"$work/app/Gemfile"
(cd "$work/app" && "$RUBY" -rbundler/setup -e 'require "heaven"')
