#!/bin/zsh
# Builds Snapper.app into ./build
set -e
cd "$(dirname "$0")"

APP=build/Snapper.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macos15.0" \
  Sources/*.swift -o "$APP/Contents/MacOS/Snapper"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Snapper</string>
  <key>CFBundleDisplayName</key><string>Snapper</string>
  <key>CFBundleIdentifier</key><string>com.shadoskill.snapper</string>
  <key>CFBundleExecutable</key><string>Snapper</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
</dict>
</plist>
PLIST

# Ad-hoc sign with a fixed designated requirement so the Screen Recording
# permission survives rebuilds.
codesign --force --sign - \
  -r='designated => identifier "com.shadoskill.snapper"' \
  "$APP"

echo "Built $APP"
