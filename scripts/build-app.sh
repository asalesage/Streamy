#!/bin/zsh
# Builds release binaries and wraps the app in dist/Streamy.app. The service is also copied inside the app.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product Streamy
swift build -c release --product streamy-service
swift build -c release --product streamy-relay
BIN=$(swift build -c release --show-bin-path)
VERSION=$(sed -n 's/.*static let version = "\(.*\)"/\1/p' Sources/StreamyCore/Storage.swift)
APP="dist/Streamy.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Streamy" "$APP/Contents/MacOS/Streamy"
cp "$BIN/streamy-service" dist/streamy-service
cp "$BIN/streamy-relay" dist/streamy-relay
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Streamy</string>
  <key>CFBundleDisplayName</key><string>Streamy</string>
  <key>CFBundleIdentifier</key><string>io.github.asalesage.streamy</string>
  <key>CFBundleExecutable</key><string>Streamy</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSHumanReadableCopyright</key><string>Streamy drives OBS. It never streams on its own.</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null
codesign --force --sign - dist/streamy-service >/dev/null
codesign --force --sign - dist/streamy-relay >/dev/null
echo "Built: $APP, dist/streamy-service and dist/streamy-relay ($VERSION)"
