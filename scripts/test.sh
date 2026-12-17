#!/bin/zsh
# Runs Nearloop's tests: the gateway apps and agents talk to (requests, streams, the API key, model switching,
# holding and resending requests while an engine restarts), when an engine is restarted, routing, thinking levels,
# tool calls, the updater and chat encryption. They build the app's own code with a test program in place of the
# app's entry point, and keep to a folder and settings of their own: the app's data is never touched.
#
#   scripts/test.sh                 the tests that need no model (about half a minute, most of it building)
#   NEARLOOP_TEST_MODEL=/path/to/a/small/model scripts/test.sh --engine
#                                   also loads that model with the engine, crashes it and freezes it, and checks
#                                   Nearloop restarts it while requests wait (a few minutes; the memory check applies)
#   NEARLOOP_TEST_FILTER=gateway scripts/test.sh
#                                   only the tests whose names contain that
#
# scripts/package.sh runs them first, and stops when one fails.
set -euo pipefail
project_dir=${0:A:h:h}
build=$(/usr/bin/mktemp -d -t nearloop-tests)
trap 'rm -rf "$build"' EXIT

# The engine the tests load, found as build-library-app.sh finds the one it bundles.
if [[ -z "${KAPITSA_BIN:-}" ]]; then
  candidate=$(/usr/bin/readlink -f /opt/homebrew/bin/kapitsa 2>/dev/null || true)
  [[ -x "$candidate" ]] || candidate="$project_dir/vendor/kapitsa/bin/kapitsa"
  [[ -x "$candidate" ]] && export KAPITSA_BIN="$candidate"
fi

sources=("$project_dir"/App/*.swift)
sources=(${sources:#*/App/Main.swift})
# The fan helper's rules (which keys it writes, whom it answers, the speeds it sets), not its entry point.
sources+=("$project_dir/FanHelper/Fans.swift" "$project_dir/FanHelper/Trust.swift")
print "Building the tests…"
/usr/bin/swiftc -swift-version 5 -parse-as-library -Onone -D NEARLOOP_TESTS \
  -target arm64-apple-macosx14.0 \
  -framework SwiftUI -framework AppKit \
  "${sources[@]}" "$project_dir"/AppTests/*.swift -o "$build/nearloop-tests"
"$build/nearloop-tests" "$@"
