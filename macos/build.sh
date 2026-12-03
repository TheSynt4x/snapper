#!/bin/sh
# Builds macos/build/Snapper.app (ad-hoc signed; no Apple developer account needed).
#   ./build.sh                 native build
#   ./build.sh install         …and copy it to ~/Applications and start it
#   VERSION=0.0.1 UNIVERSAL=1 ./build.sh   what scripts/release.sh uses (arm64 + x86_64)
set -e
cd "$(dirname "$0")"
VERSION="${VERSION:-0.0.0-dev}"
ID=io.github.thesynt4x.snapper
APP=build/Snapper.app
rm -rf build
mkdir -p "$APP/Contents/MacOS"

if [ -n "$UNIVERSAL" ]; then
  for arch in arm64 x86_64; do
    swiftc -O -swift-version 5 -target "$arch-apple-macos15" main.swift -o "build/Snapper-$arch"
  done
  lipo -create build/Snapper-arm64 build/Snapper-x86_64 -output "$APP/Contents/MacOS/Snapper"
  rm build/Snapper-arm64 build/Snapper-x86_64
else
  swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos15" main.swift -o "$APP/Contents/MacOS/Snapper"
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$ID</string>
  <key>CFBundleName</key><string>Snapper</string>
  <key>CFBundleExecutable</key><string>Snapper</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSScreenCaptureUsageDescription</key><string>Snapper captures the screen region you select.</string>
</dict></plist>
EOF

# "-" = ad-hoc signature: runs on Apple Silicon without a paid developer ID.
codesign --force --sign - --identifier "$ID" "$APP"
codesign --verify --strict "$APP"
echo "built $APP ($VERSION)"

if [ "$1" = "install" ]; then
  pkill -x Snapper || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/Snapper.app
  cp -R "$APP" ~/Applications/
  open ~/Applications/Snapper.app
  echo "installed to ~/Applications/Snapper.app"
fi
