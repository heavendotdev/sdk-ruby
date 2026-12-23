#!/usr/bin/env bash
# The release check of the Ruby SDK against a real Heaven: build the gem
# from this checkout, install it into an empty gem directory and run
# script/live.rb with it from outside the repository. Use a deployment of
# your own with test credit, never customers' projects.
#
#   HEAVEN_TEST_ORIGIN=https://localhost:8743 HEAVEN_API_KEY=... script/live.sh
#   HEAVEN_TEST_COMMAND_SLOTS=16 script/live.sh   # a guest that runs 16 commands at once
#   RUBY=/path/to/ruby script/live.sh bench SANDBOX
#
# It exits with the status of live.rb: 0 when every check passed.
set -euo pipefail
cd "$(dirname "$0")/.."
RUBY=${RUBY:-ruby}
: "${HEAVEN_TEST_ORIGIN:?Set HEAVEN_TEST_ORIGIN to the origin of a deployment of your own.}"
: "${HEAVEN_API_KEY:?Set HEAVEN_API_KEY to a project key of that deployment.}"
work=$(mktemp -d "${TMPDIR:-/tmp}/heaven-ruby-live.XXXXXX")
trap 'rm -rf "$work"' EXIT

echo "checkout $(git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)$(git diff --quiet HEAD -- . 2>/dev/null || echo ' with changes')"
"$RUBY" -S gem build heaven-sdk.gemspec --output "$work/heaven-sdk.gem" >/dev/null
"$RUBY" -S gem install --local --no-document --install-dir "$work/gems" "$work/heaven-sdk.gem" >/dev/null
echo "gem $(sha256sum "$work/heaven-sdk.gem" 2>/dev/null || shasum -a 256 "$work/heaven-sdk.gem")"
cp script/live.rb "$work/"
default_gems=$("$RUBY" -e 'print Gem.path.join(":")')
cd "$work"
# Nothing from this checkout: only the installed gem has heaven.
env -u RUBYLIB -u RUBYOPT HEAVEN_TEST_GEM="$work/gems" GEM_PATH="$work/gems:$default_gems" "$RUBY" -w live.rb "$@"
