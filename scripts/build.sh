#!/bin/bash
# Builds Ledge in release mode and assembles build/Ledge.app (ad-hoc signed, local use).
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/Ledge"
APP=build/Ledge.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Ledge"
# Now-playing helper: our own dylib, loaded by /usr/bin/perl (see Helper/ledge-media.pl).
clang -dynamiclib -fobjc-arc -O2 -arch arm64 -mmacosx-version-min=14.0 \
  -framework Foundation -framework ImageIO -framework CoreGraphics \
  -o "$APP/Contents/Resources/libledgemedia.dylib" Helper/ledge_media.m
cp Helper/ledge-media.pl "$APP/Contents/Resources/"
cp Helper/ledge-claude-hook.sh "$APP/Contents/Resources/"
chmod +x "$APP/Contents/Resources/ledge-claude-hook.sh"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# Google OAuth client for this build (kept out of source control).
if [ -f Config/GoogleClient.plist ]; then
  cp Config/GoogleClient.plist "$APP/Contents/Resources/GoogleClient.plist"
else
  rm -f "$APP/Contents/Resources/GoogleClient.plist"
fi
# Stable local identity (see README): keeps macOS permissions and Keychain access
# across rebuilds. Falls back to ad-hoc signing if the certificate is missing.
SIGN_ID="Ledge Local Signing"
security find-identity 2>/dev/null | grep -q "\"$SIGN_ID\"" || SIGN_ID="-"
codesign --force --sign "$SIGN_ID" "$APP/Contents/Resources/libledgemedia.dylib"
cp Resources/Info.plist "$APP/Contents/Info.plist"
strip -x "$APP/Contents/MacOS/Ledge" 2>/dev/null || true
codesign --force --sign "$SIGN_ID" "$APP"
echo "Built $APP ($(du -sh "$APP" | cut -f1))"

# ./scripts/build.sh --install: replace /Applications/Ledge.app and relaunch it.
if [ "${1:-}" = "--install" ]; then
  pkill -x Ledge 2>/dev/null && sleep 0.7 || true
  rm -rf /Applications/Ledge.app
  ditto "$APP" /Applications/Ledge.app
  open /Applications/Ledge.app
  echo "Installed /Applications/Ledge.app"
fi
