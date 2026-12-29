#!/bin/sh
# Builds coretest, signs it, and installs it on an iPhone or iPad:
#   build.sh            both apps: "Core Test", a game with Game Mode as Slashplayed is, and "Core Test Plain", which isn't
#   build.sh game|plain one of them
#   build.sh sim        both for the Simulator, ad hoc signed (out/sim/; it runs on the Mac's cores)
#   build.sh mac        a command-line tool (out/coretest)
# SP_NO_INSTALL=1 builds without installing, and without signing when SP_TEAM or SP_SIGN_ID isn't set. Env: SP_DEVICE,
# SP_TEAM, SP_SIGN_ID, SP_PROFILE (scripts/config.sh; as research/jittest).
set -euo pipefail
cd "$(dirname "$0")"
WHAT=${1:-both}
case $WHAT in both|game|plain|sim|mac) ;; *) echo "usage: $0 [game|plain|sim|mac]" >&2; exit 1 ;; esac
OUT=out
FLAGS="-fobjc-arc -O2 -Wall -Wextra -Wno-unused-function -Wno-unused-variable"
FRAMEWORKS="-framework Foundation -framework Metal -framework QuartzCore -framework AudioToolbox -framework CoreFoundation"
mkdir -p $OUT
if [ "$WHAT" = mac ]; then
  # shellcheck disable=SC2086
  xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 $FLAGS coretest.m main.m -o $OUT/coretest $FRAMEWORKS -framework AppKit
  echo "built $OUT/coretest" >&2
  exit 0
fi
: "${SP_PLATFORM:=ios}"
[ "$SP_PLATFORM" = ios ] || { echo "coretest is for an iPhone or iPad (SP_PLATFORM=ios), not $SP_PLATFORM" >&2; exit 1; }
set +u  # platform.sh and config.sh ask after variables that may be unset
. ../../scripts/platform.sh
SIGN=1
if [ "$WHAT" = sim ]; then
  SP_SDK=iphonesimulator SP_TARGET=arm64-apple-ios$SP_MINOS-simulator _plat=iPhoneSimulator OUT=out/sim SIGN=adhoc
elif [ "${SP_NO_INSTALL:-}" = 1 ] && { [ -z "$SP_TEAM" ] || [ -z "$SP_SIGN_ID" ]; }; then
  echo "SP_TEAM or SP_SIGN_ID isn't set: building unsigned, to see that it builds" >&2
  SIGN=0
else
  sp_need SP_TEAM SP_SIGN_ID
fi
set -u

build() {  # <game|plain>
  if [ "$1" = game ]; then
    app=$OUT/SPCoreTest.app id=com.strawdynamics.spcoretest name="Core Test" build="game mode"
    # What the device app has (scripts/platform.sh), so iOS turns Game Mode on for it.
    keys='<key>LSApplicationCategoryType</key><string>public.app-category.games</string><key>LSSupportsGameMode</key><true/>'
  else
    app=$OUT/SPCoreTestPlain.app id=com.strawdynamics.spcoretest.plain name="Core Test Plain" build="plain"
    keys='<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string><key>LSSupportsGameMode</key><false/>'
  fi
  rm -rf "$app" && mkdir -p "$app"
  # shellcheck disable=SC2086
  xcrun --sdk "$SP_SDK" clang -target "$SP_TARGET" $FLAGS coretest.m main.m -o "$app/SPCoreTest" $FRAMEWORKS -framework UIKit
  sp_plist Info.plist "$app/Info.plist.in" "$id"
  sed -e "s/@NAME@/$name/" -e "s/@BUILD@/$build/" -e "s#@GAME_KEYS@#$keys#" "$app/Info.plist.in" > "$app/Info.plist"
  rm "$app/Info.plist.in"
  plutil -lint -s "$app/Info.plist"
  case $SIGN in
    adhoc) codesign -s - -f "$app" 2>/dev/null ;;
    1)
      profile=${SP_PROFILE:-$(sp_profile "$id")}
      [ -f "$profile" ] || { echo "no provisioning profile for $id, and no team wildcard one (set SP_PROFILE)" >&2; exit 1; }
      cp "$profile" "$app/embedded.mobileprovision"
      cat > "$OUT/entitlements.plist" <<EOT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>application-identifier</key><string>$SP_TEAM.$id</string>
  <key>com.apple.developer.team-identifier</key><string>$SP_TEAM</string>
  <key>get-task-allow</key><true/>
</dict></plist>
EOT
      codesign -f -s "$SP_SIGN_ID" --entitlements "$OUT/entitlements.plist" "$app" ;;
  esac
  echo "built $app" >&2
  if [ "$SIGN" = 1 ] && [ "${SP_NO_INSTALL:-}" != 1 ]; then
    sp_need_device
    xcrun devicectl device install app --device "$SP_DEVICE" "$app"
  fi
}
case $WHAT in both|sim) build game; build plain ;; *) build "$WHAT" ;; esac
