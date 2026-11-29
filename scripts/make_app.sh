#!/usr/bin/env bash
# Builds StemDJ.app (arm64, release) with the Core ML model inside.
#   scripts/make_app.sh <StemModel.mlpackage> <StemModel.json> <version> [out dir]
set -euo pipefail
MODEL=$1; META=$2; VERSION=$3; OUT=${4:-build}
swift build -c release --arch arm64 --product StemDJMac
BIN=$(swift build -c release --arch arm64 --show-bin-path)/StemDJMac
APP="$OUT/StemDJ.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/StemDJMac"
cp -R "$MODEL" "$APP/Contents/Resources/StemModel.mlpackage"
cp "$META" "$APP/Contents/Resources/StemModel.json"
cp Sources/CLame/COPYING "$APP/Contents/Resources/LAME-COPYING.txt"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.znikang.stemdj.mac</string>
  <key>CFBundleName</key><string>StemDJ</string>
  <key>CFBundleDisplayName</key><string>StemDJ</string>
  <key>CFBundleExecutable</key><string>StemDJMac</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>讓同一個 Wi‑Fi 的手機 StemDJ 把歌傳給這台 Mac 分軌。</string>
  <key>NSBonjourServices</key><array><string>_stemdj._tcp</string></array>
</dict>
</plist>
PLIST
# Ad-hoc signature (no Apple developer account): macOS asks once to allow it.
codesign --force --deep --sign - "$APP"
echo "built $APP"
