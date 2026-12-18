#!/bin/bash
# Builds build/Ledge-<version>.dmg: a styled drag-to-Applications installer.
#   ./scripts/make-dmg.sh            (builds the app first)
# Needs only tools that ship with macOS. The first run asks once to let the
# terminal control Finder (that's how the window layout is saved).
set -euo pipefail
cd "$(dirname "$0")/.."

bash scripts/build.sh
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
APP=build/Ledge.app
OUT="build/Ledge-$VERSION.dmg"
VOL="Ledge"
STAGE=$(mktemp -d)
RW=$(mktemp -u).dmg
trap 'rm -rf "$STAGE" "$RW"' EXIT

# Background art (regenerated if the script changed).
if [ ! -f Resources/dmg/background.tiff ] || [ scripts/dmg-background.swift -nt Resources/dmg/background.tiff ]; then
  swift scripts/dmg-background.swift Resources/dmg
  tiffutil -cathidpicheck Resources/dmg/background.png Resources/dmg/background@2x.png -out Resources/dmg/background.tiff
fi

ditto "$APP" "$STAGE/Ledge.app"
ln -s /Applications "$STAGE/Applications"
mkdir "$STAGE/.background"
cp Resources/dmg/background.tiff "$STAGE/.background/background.tiff"
cp Resources/AppIcon.icns "$STAGE/.VolumeIcon.icns"

# Detach any leftover volume with the same name from an earlier run.
[ -d "/Volumes/$VOL" ] && hdiutil detach "/Volumes/$VOL" -force -quiet || true
hdiutil create -quiet -srcfolder "$STAGE" -volname "$VOL" -fs HFS+ -format UDRW -size 60m "$RW"
DEV=$(hdiutil attach -readwrite -noverify -noautoopen "$RW" | awk '/Apple_HFS/ {print $1}')
MNT="/Volumes/$VOL"
# Custom volume icon.
command -v SetFile >/dev/null && SetFile -a C "$MNT" || true

osascript <<OSA
tell application "Finder"
  tell disk "$VOL"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    try
      set pathbar visible of container window to false
    end try
    set the bounds of container window to {200, 120, 860, 568}
    set opts to the icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 112
    set text size of opts to 13
    set background picture of opts to file ".background:background.tiff"
    set position of item "Ledge.app" of container window to {170, 210}
    set position of item "Applications" of container window to {490, 210}
    update without registering applications
    delay 1
    close
  end tell
end tell
OSA

sync
hdiutil detach "$DEV" -quiet || hdiutil detach "$DEV" -force -quiet
rm -f "$OUT"
hdiutil convert -quiet "$RW" -format UDZO -imagekey zlib-level=9 -o "$OUT"
echo "Built $OUT ($(du -h "$OUT" | cut -f1))"
