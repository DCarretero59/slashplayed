#!/bin/sh
# Runs the companion's unit tests (apps/companion/Tests; needs xcodegen). Extra arguments go to
# xcodebuild, e.g. -only-testing:SPCompanionTests/ClientAssemblyTests, and make it one plain run.
#
# Without any, the suite runs in two parts. First the PlayHarness classes, side by side in processes of their
# own: they run the app's Play and sync against a made-up phone, each on files of its own, and are most of the
# suite's work. Then every other class one after another, since some of those time threads and frames, which a
# busy Mac would fail. The first part's list is read from the sources, and the second is whatever isn't in it,
# so a new class can't be left out of both.
set -e
cd "$(dirname "$0")"
OUT=$(cd ../.. && pwd)/build/companion-tests
./idevice-config.sh
xcodegen generate --quiet
# xcodebuild gives the tests only TEST_RUNNER_-prefixed variables, not DEVELOPER_DIR, so a test's xcrun
# falls back to xcode-select's choice: often the Command Line Tools, whose older llvm-cxxfilt leaves Rust
# symbols mangled (AcknowledgementsTests then finds no crates). Hand the tests the Xcode that builds them.
if [ -n "${DEVELOPER_DIR:-}" ]; then export TEST_RUNNER_DEVELOPER_DIR="$DEVELOPER_DIR"; fi
# No test diagnostics: by default xcodebuild spends ~8 s after the last test collecting a system log
# archive into the result bundle (235 MB against 1.7 MB without), even when every test passed. A
# caller after one for a failure can still ask: a later -collect-test-diagnostics in "$@" wins.
XCB="xcodebuild -project SPCompanion.xcodeproj -scheme SPCompanion -quiet"

# What failed in a result bundle, and where the time went.
report() {
  [ -n "$1" ] && [ -e "$1" ] || return 0
  xcrun xcresulttool get test-results summary --path "$1" 2>/dev/null | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
failures = data.get("testFailures") or []
if not failures:
    sys.exit(0)
print(f"\nFailure details ({len(failures)}):")
for f in failures:
    name = f.get("testIdentifierString") or f.get("testName") or "<unknown>"
    msg = (f.get("failureText") or "").strip()
    print(f"  {name}: {msg}")
' || true
  xcrun xcresulttool get test-results tests --path "$1" 2>/dev/null | python3 -c '
import collections, json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
results, classes = collections.Counter(), collections.Counter()
def walk(node, suite):
    if node.get("nodeType") == "Test Suite": suite = node["name"]
    if node.get("nodeType") == "Test Case":
        results[node.get("result", "?")] += 1
        classes[suite] += node.get("durationInSeconds") or 0
    for child in node.get("children", []): walk(child, suite)
for node in data.get("testNodes", []): walk(node, "")
counts = ", ".join(f"{n} {what.lower()}" for what, n in sorted(results.items()))
print(f"\n{sum(results.values())} tests: {counts}. The slowest classes:")
for name, seconds in classes.most_common(10): print(f"  {seconds:6.1f} s  {name}")
' || true
}

if [ $# -eq 0 ]; then
  SIDE=$(sed -nE 's/^(final )?class ([A-Za-z0-9]+) *: *PlayHarness.*/\2/p' Tests/*.swift)
  if [ -z "$SIDE" ]; then echo "test.sh: no PlayHarness class found in Tests/, so the parts can't be told apart" >&2; exit 1; fi
  ONLY=; SKIP=
  for c in $SIDE; do ONLY="$ONLY -only-testing:SPCompanionTests/$c"; SKIP="$SKIP -skip-testing:SPCompanionTests/$c"; done
  $XCB -derivedDataPath "$OUT" build-for-testing
  status=0
  # A test that hangs is stopped and named after 10 minutes, and the rest still run: without a limit one took all of a
  # GitHub job's hour, and as xcodebuild says nothing until the part is over, the log couldn't say which. The slowest
  # test takes 80 s there.
  LIMIT="-test-timeouts-enabled YES -default-test-execution-time-allowance 600 -maximum-test-execution-time-allowance 600"
  # $1 names the part's result bundle; the rest goes to xcodebuild. The second part runs whatever the first came to.
  part() {
    bundle="$OUT/Logs/Test/$1.xcresult"; shift
    rm -rf "$bundle"
    $XCB -derivedDataPath "$OUT" test-without-building -collect-test-diagnostics never $LIMIT \
      -resultBundlePath "$bundle" "$@" || status=$?
    report "$bundle"
  }
  # Unquoted on purpose: one argument a class, and no class name has a space.
  part side-by-side -parallel-testing-enabled YES -parallel-testing-worker-count "$(sysctl -n hw.ncpu)" $ONLY
  part one-by-one -parallel-testing-enabled NO $SKIP
  exit "$status"
fi

BUNDLE=
NEXT=0
for arg in "$@"; do
  if [ "$NEXT" -eq 1 ]; then BUNDLE="$arg"; NEXT=0
  elif [ "$arg" = "-resultBundlePath" ]; then NEXT=1
  fi
done
PREV=
if [ -z "$BUNDLE" ]; then
  PREV=$(ls -td "$OUT/Logs/Test"/*.xcresult 2>/dev/null | head -n 1 || true)
fi
status=0
$XCB -derivedDataPath "$OUT" test -collect-test-diagnostics never "$@" || status=$?
if [ -z "$BUNDLE" ]; then
  BUNDLE=$(ls -td "$OUT/Logs/Test"/*.xcresult 2>/dev/null | head -n 1 || true)
  if [ "$BUNDLE" = "$PREV" ]; then BUNDLE=; fi
fi
report "$BUNDLE"
exit "$status"
