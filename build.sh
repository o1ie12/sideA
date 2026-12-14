#!/bin/zsh
# Builds "Side A.app" next to this script. Needs only Apple's Command Line Tools.
set -e
cd "${0:A:h}"
APP="Side A.app"
rm -rf "$APP" build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build

swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
  Sources/main.swift -o "$APP/Contents/MacOS/SideA" \
  -framework SwiftUI -framework AppKit 2>&1 | grep -v "^$" || true
[ -x "$APP/Contents/MacOS/SideA" ] || { echo "build failed"; exit 1; }

# App icon, rendered by the app itself from the same turntable parts
"$APP/Contents/MacOS/SideA" --icon build/icon.png >/dev/null
ICONSET=build/AppIcon.iconset; mkdir -p $ICONSET
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon.png --out $ICONSET/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) build/icon.png --out $ICONSET/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns $ICONSET -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Side A</string>
  <key>CFBundleDisplayName</key><string>Side A</string>
  <key>CFBundleIdentifier</key><string>local.sidea.player</string>
  <key>CFBundleExecutable</key><string>SideA</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.2.2</string>
  <key>CFBundleVersion</key><string>10</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Side A shows what's playing in Spotify and lets you play, pause and skip.</string>
</dict></plist>
PLIST

codesign --force --sign - "$APP" >/dev/null 2>&1
echo "built: $PWD/$APP"
