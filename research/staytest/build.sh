#!/bin/sh
# Builds staytest for the Simulator with the shims' own sources: build.sh <out dir> [noaudio]
# noaudio leaves UIBackgroundModes out of its Info.plist, as the app had it before. Then, with a booted Simulator:
#   ./server.py 7337 &     # prints its address
#   xcrun simctl install <udid> <out dir>/staytest.app
#   echo "awake <address> 7337" > "$(xcrun simctl get_app_container <udid> com.strawdynamics.slashplayed.staytest data)/Documents/staytest.txt"
# Open it, go to the home screen, and read its Documents/spconsole.log next to what the server says.
set -euo pipefail
[ $# -ge 1 ] || { echo "usage: $0 <out dir> [noaudio]" >&2; exit 1; }
mkdir -p "$1"
OUT=$(cd "$1" && pwd)
cd "$(dirname "$0")"
APP=$OUT/staytest.app
rm -rf "$APP" && mkdir -p "$APP/Frameworks"
F=$APP/Frameworks
CC="xcrun --sdk iphonesimulator clang -target arm64-apple-ios26.0-simulator -O1 -Wno-objc-root-class -Wno-unguarded-availability-new"
SHIMS=../../shims
$CC -dynamiclib $SHIMS/system/spdl.c -o "$F/libspdl.dylib" -install_name @rpath/libspdl.dylib
$CC -dynamiclib $SHIMS/system/spsystem.c -o "$F/libspSystem.dylib" -install_name @rpath/libspSystem.dylib \
  -Wl,-reexport-lSystem.B "$F/libspdl.dylib"
$CC -fobjc-arc -dynamiclib $SHIMS/generated/libspAudioToolbox.m -o "$F/libspAudioToolbox.dylib" \
  -install_name @rpath/libspAudioToolbox.dylib -framework Foundation -Wl,-reexport_framework,AudioToolbox
# libspSystem first: the app's connect and close are its.
$CC -fobjc-arc main.m -o "$APP/staytest" "$F/libspSystem.dylib" "$F/libspAudioToolbox.dylib" \
  -Wl,-rpath,@executable_path/Frameworks -framework Foundation -framework UIKit -framework Metal -framework QuartzCore \
  -framework AVFAudio
cat > "$APP/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.strawdynamics.slashplayed.staytest</string>
  <key>CFBundleExecutable</key><string>staytest</string>
  <key>CFBundleName</key><string>staytest</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>MinimumOSVersion</key><string>26.0</string>
  <key>UIDeviceFamily</key><array><integer>1</integer></array>
  <key>UILaunchScreen</key><dict/>
  <key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>
  $([ "${2:-}" = noaudio ] || echo '<key>UIBackgroundModes</key><array><string>audio</string></array>')
</dict></plist>
PLIST
codesign -s - --force "$F"/*.dylib "$APP" 2>/dev/null
echo "$APP"
