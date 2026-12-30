#!/bin/bash
# Packages build/Dashcam Viewer.app as a drag-to-Applications disk image. Run build-app.sh first.
# Arranging the window uses Finder, so macOS may ask to allow it; without that the image still works.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="build/Dashcam Viewer.app"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
OUT="build/Dashcam-Viewer-$VERSION.dmg"
NAME="Dashcam Viewer $VERSION"
T=$(mktemp -d); M=""
trap '[ -z "$M" ] || hdiutil detach -quiet "$M" || true; rm -rf "$T"' EXIT
[ ! -e "/Volumes/$NAME" ] || { echo "Eject \"$NAME\" first."; exit 1; }
mkdir "$T/root"
ditto "$APP" "$T/root/Dashcam Viewer.app"
ln -s /Applications "$T/root/Applications"
hdiutil create -quiet -volname "$NAME" -srcfolder "$T/root" -fs HFS+ -format UDRW "$T/rw.dmg"
hdiutil attach -quiet -readwrite -noverify -noautoopen "$T/rw.dmg"
M="/Volumes/$NAME"
osascript - "$NAME" <<'A' || echo "Finder couldn't arrange the window; continuing without a layout."
on run argv
  with timeout of 40 seconds
    tell application "Finder" to tell disk (item 1 of argv)
      open
      set w to container window
      set current view of w to icon view
      set toolbar visible of w to false
      set statusbar visible of w to false
      set bounds of w to {300, 200, 840, 540}
      set o to icon view options of w
      set arrangement of o to not arranged
      set icon size of o to 112
      set position of item "Dashcam Viewer.app" to {145, 150}
      set position of item "Applications" to {395, 150}
      update without registering applications
      delay 1
      close
    end tell
  end timeout
end run
A
sync
for i in 1 2 3 4 5; do hdiutil detach -quiet "$M" && { M=""; break; }; sleep 1; done
[ -z "$M" ]
hdiutil convert -quiet "$T/rw.dmg" -format UDZO -imagekey zlib-level=9 -ov -o "$OUT"
echo "Packaged $OUT"
