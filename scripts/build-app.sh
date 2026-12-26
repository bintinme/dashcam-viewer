#!/bin/bash
# Builds build/Dashcam Viewer.app for Apple silicon and Intel. Add --zip to also package it for release.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=2.2
for arch in arm64 x86_64; do
  swift build -c release --product DashcamViewer --triple $arch-apple-macosx14.0 --scratch-path .build/$arch -Xswiftc -file-prefix-map -Xswiftc "$PWD=."
done
APP="build/Dashcam Viewer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/AppIcon.icns LICENSE "$APP/Contents/Resources/"
lipo -create .build/arm64/release/DashcamViewer .build/x86_64/release/DashcamViewer -output "$APP/Contents/MacOS/DashcamViewer"
strip -S -x "$APP/Contents/MacOS/DashcamViewer"   # also drops local build paths
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.bintinme.dashcam-viewer</string>
<key>CFBundleName</key><string>Dashcam Viewer</string>
<key>CFBundleExecutable</key><string>DashcamViewer</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.video</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSHumanReadableCopyright</key><string>© December 2026 bintin</string>
<key>NSLocalNetworkUsageDescription</key><string>Connects to your camera over its Wi-Fi.</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
</dict></plist>
P
codesign --force --sign - "$APP"
echo "Built $APP"
if [ "${1:-}" = --zip ]; then
  ditto -c -k --keepParent "$APP" "build/Dashcam-Viewer-$VERSION.zip"
  echo "Packaged build/Dashcam-Viewer-$VERSION.zip"
fi
