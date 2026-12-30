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
cp -R Resources/ChordModel.mlpackage "$APP/Contents/Resources/ChordModel.mlpackage"
cp Resources/BTC-LICENSE.txt "$APP/Contents/Resources/BTC-LICENSE.txt"
# Cohere Transcribe 2 (歌詞辨識, 測試中) run through this script in their own Python env.
cp Resources/cohere_transcribe.py "$APP/Contents/Resources/cohere_transcribe.py"
# 改風格 (ACE-Step cover) runs through this script in its own Python env.
cp Resources/ace_cover.py "$APP/Contents/Resources/ace_cover.py"
cp Resources/drum_analyze.py "$APP/Contents/Resources/drum_analyze.py"
# App icon: built with Apple's own tools from Resources/AppIcon.png (the
# committed .icns is the fallback if iconutil isn't there).
ICONSET=$(mktemp -d)/AppIcon.iconset
mkdir -p "$ICONSET"
if command -v iconutil >/dev/null && command -v sips >/dev/null; then
  for s in 16 32 128 256 512; do
    sips -z $s $s Resources/AppIcon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) Resources/AppIcon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
else
  cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi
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
# Finder / Dock cache icons by path: tell them this bundle changed.
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" 2>/dev/null || true
echo "built $APP"
