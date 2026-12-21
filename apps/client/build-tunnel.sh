#!/bin/sh
# Builds Slashplayed's own loopback VPN's executable (tunnel/SPTunnelProvider.swift: a packet-tunnel extension,
# PlugIns/SPTunnel.appex in a paid team's device app) for SP_PLATFORM (scripts/platform.sh):
#   apps/client/build-tunnel.sh <output>
# Unsigned, like build-helper.sh: apps/client/build.sh puts it in the app it builds, the companion's
# bundle-resources.sh in the companion, which assembles the app itself. The appex's Info.plist is the
# template tunnel/Info.plist, filled when the app is assembled (its bundle ID is the app's plus .tunnel).
set -eu
[ $# -eq 1 ] && [ -n "$1" ] || { echo "usage: $0 <output>" >&2; exit 1; }
OUT=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
cd "$(dirname "$0")"
. ../../scripts/platform.sh
# NSExtensionMain (Foundation's) is the entry point, as for any app extension; -application-extension keeps
# the code to extension-safe API.
xcrun --sdk $SP_SDK swiftc -target $SP_TARGET -O -parse-as-library -application-extension \
  -Xlinker -e -Xlinker _NSExtensionMain -framework NetworkExtension tunnel/SPTunnelProvider.swift -o "$OUT"
