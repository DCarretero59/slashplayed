#!/bin/sh
# Builds and runs the timing on this Mac (README.md): run.sh [gpu|energy|cpu], all three (about two minutes) without.
# Leave the Mac alone meanwhile.
set -euo pipefail
cd "$(dirname "$0")"
OUT=$(mktemp -d "${TMPDIR:-/tmp}/depthdraw.XXXXXX")
trap 'rm -rf "$OUT"' EXIT
clang -O2 -fobjc-arc -Wno-unused-function -framework Metal -framework QuartzCore -framework Foundation main.m -o "$OUT/depthdraw"
"$OUT/depthdraw" "${1:-all}"
