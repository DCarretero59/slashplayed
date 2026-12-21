#!/bin/bash
# Builds SPTunnelTest for a device with Xcode's automatic signing (registering the device and enabling the
# Network Extensions capability on both App IDs, as the companion's stub build does for its own), and installs it.
#   ./build.sh            team SP_TEAM, device SP_DEVICE (config/local.env), bundle IDs com.strawdynamics.sptunneltest(.tunnel)
#   SP_TEAM=<free team> SP_ID_PREFIX=<prefix> SP_NO_INSTALL=1 ./build.sh   what a free Personal Team gets
# SP_PLATFORM picks the platform (xros, ios), as the other harnesses.
set -euo pipefail
cd "$(dirname "$0")"
. ../../scripts/platform.sh
sp_need SP_TEAM
: "${SP_ID_PREFIX:=com.strawdynamics}"
case $SP_PLATFORM in xros) DEST=visionOS SDK=xros ;; ios) DEST=iOS SDK=iphoneos ;; esac
if [ -n "${SP_NO_INSTALL:-}" ] && [ -z "${SP_DEVICE:-}" ]; then dest="generic/platform=$DEST"; else sp_need_device; dest="id=$SP_DEVICE"; fi
xcodegen generate --quiet
LOG=../../work/tunneltest-build.log
mkdir -p ../../work
status=0
xcodebuild -project SPTunnelTest.xcodeproj -scheme SPTunnelTest -sdk $SDK -destination "$dest" -derivedDataPath ../../work/tunneltest \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM="$SP_TEAM" SP_ID_PREFIX="$SP_ID_PREFIX" build \
  > $LOG 2>&1 || status=$?
grep -E ' error: |^\*\* ' $LOG | sort -u || true
[ $status = 0 ] || { echo "build.sh: xcodebuild failed ($status); the whole log is $LOG" >&2; exit $status; }
APP=$(ls -d ../../work/tunneltest/Build/Products/Debug-$SDK/SPTunnelTest.app)
for b in "$APP" "$APP/PlugIns/SPTunnel.appex"; do
  # plutil's key paths split on dots, so the entitlement is grepped out of the whole dump.
  echo "$(basename "$b"): $(codesign -d --entitlements - --xml "$b" 2>/dev/null | plutil -convert json -o - - |
    python3 -c 'import json,sys; print(json.load(sys.stdin).get("com.apple.developer.networking.networkextension", "no networkextension entitlement"))')"
done
[ -z "${SP_NO_INSTALL:-}" ] || exit 0
xcrun devicectl device install app --device "$SP_DEVICE" "$APP"
