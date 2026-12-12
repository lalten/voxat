#!/bin/bash
# Packages build/Denoise.app into build/Denoise-<version>.dmg (drag-to-Applications layout).
# Run scripts/build-app.sh first. Prints the DMG path on the last line.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Denoise.app"
[ -d "$APP" ] || { echo "Missing $APP; run scripts/build-app.sh first" >&2; exit 1; }
VERSION="$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString)"
DMG="$ROOT/build/Denoise-$VERSION.dmg"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp "$APP/Contents/Resources/AppIcon.icns" "$STAGE/.VolumeIcon.icns"

rm -f "$DMG"
RW="$STAGE.rw.dmg"
hdiutil create -quiet -volname "Denoise $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDRW -ov "$RW"
# Give the mounted volume the app's icon.
MNT="$(hdiutil attach -nobrowse -noautoopen "$RW" | awk -F'\t' '/\/Volumes\// {print $NF}')"
SetFile -a C "$MNT" 2>/dev/null || true
hdiutil detach -quiet "$MNT"
hdiutil convert -quiet "$RW" -format UDZO -imagekey zlib-level=9 -o "$DMG"
rm -f "$RW"
echo "$DMG"
