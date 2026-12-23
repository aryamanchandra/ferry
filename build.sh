#!/bin/bash
# Builds build/Ferry.app.
#   ./build.sh                  universal release build, signed for this Mac only
#   ./build.sh debug            debug build, adds --demo
#   SIGN_IDENTITY="Developer ID Application: …" ./build.sh    for sharing (then notarize)
set -euo pipefail
cd "$(dirname "$0")"
CONFIG="${1:-release}"
ARCHS=()
[ "$CONFIG" = release ] && ARCHS=(--arch arm64 --arch x86_64)
swift build -c "$CONFIG" --product Ferry ${ARCHS[@]+"${ARCHS[@]}"}
BIN="$(swift build -c "$CONFIG" ${ARCHS[@]+"${ARCHS[@]}"} --show-bin-path)/Ferry"

APP=build/Ferry.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
if [ -n "${SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"
fi
echo "Built $APP"
