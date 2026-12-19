#!/bin/sh
# Builds build/Lightdancer.app (ad-hoc signed). Usage: ./build.sh
set -e
cd "$(dirname "$0")"
APP=build/Lightdancer.app
MODCACHE="${TMPDIR:-/tmp}/lightdancer-modcache"   # the default cache location is not writable in sandboxes
mkdir -p "$APP/Contents/MacOS" "$MODCACHE"
swiftc -O -target "$(uname -m)-apple-macos14.2" -module-cache-path "$MODCACHE" \
    Sources/*.swift -o "$APP/Contents/MacOS/Lightdancer"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "built $APP"
