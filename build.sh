#!/bin/bash
# Builds build/Ferry.app.
#   ./build.sh           for Apple silicon and Intel
#   ./build.sh install   also copies it to /Applications and reopens it
#   ./build.sh debug     debug build, adds --demo
# Signed with your Apple Development certificate if there is one. Set SIGN_IDENTITY to use another.
set -euo pipefail
cd "$(dirname "$0")"
CONFIG=release ARCHS=(--arch arm64 --arch x86_64)
if [ "${1:-}" = debug ]; then CONFIG=debug ARCHS=(); fi
swift build -c "$CONFIG" --product Ferry ${ARCHS[@]+"${ARCHS[@]}"}
BIN="$(swift build -c "$CONFIG" ${ARCHS[@]+"${ARCHS[@]}"} --show-bin-path)/Ferry"

APP=build/Ferry.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
if [ -z "${SIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY=-
  if security find-identity -v -p codesigning | grep -q "Apple Development"; then SIGN_IDENTITY="Apple Development"; fi
fi
SIGN=(--force --options runtime --sign "$SIGN_IDENTITY")
[ "$SIGN_IDENTITY" = - ] || SIGN+=(--timestamp)
codesign "${SIGN[@]}" "$APP"
echo "Built $APP"

if [ "${1:-}" = install ]; then
  pkill -x Ferry && sleep 1 || true
  rm -rf /Applications/Ferry.app
  ditto "$APP" /Applications/Ferry.app
  open /Applications/Ferry.app
  echo "Installed /Applications/Ferry.app"
fi
