#!/bin/sh
# Runs the companion's unit tests (apps/companion/Tests; needs xcodegen). Extra arguments go to
# xcodebuild, e.g. -only-testing:SPCompanionTests/ClientAssemblyTests.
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
xcodebuild -project SPCompanion.xcodeproj -scheme SPCompanion -derivedDataPath "$OUT" -quiet test \
  -collect-test-diagnostics never "$@" || status=$?
if [ "$status" -ne 0 ]; then
  if [ -z "$BUNDLE" ]; then
    BUNDLE=$(ls -td "$OUT/Logs/Test"/*.xcresult 2>/dev/null | head -n 1 || true)
    if [ "$BUNDLE" = "$PREV" ]; then BUNDLE=; fi
  fi
  if [ -n "$BUNDLE" ] && [ -e "$BUNDLE" ]; then
    xcrun xcresulttool get test-results summary --path "$BUNDLE" 2>/dev/null | python3 -c '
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
  fi
fi
exit "$status"
