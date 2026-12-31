#!/bin/sh
# Builds MacOsWithBlackjackAndHookers.app (cgo is required for Cocoa/IOKit).
set -e
cd "$(dirname "$0")"
APP=MacOsWithBlackjackAndHookers
VERSION=0.4.0
rm -rf "$APP.app"
mkdir -p "$APP.app/Contents/MacOS" "$APP.app/Contents/Resources"
# -trimpath: no paths of this Mac (user name) in the program
CGO_ENABLED=1 go build -trimpath -ldflags="-s -w" -o "$APP.app/Contents/MacOS/$APP" .
# Fan helper (runs as root, see fanhelper/fanhelper.c)
clang -O2 -Wall -framework IOKit -framework CoreFoundation -o "$APP.app/Contents/Resources/fanhelper" fanhelper/fanhelper.c
cp fanhelper/install.sh "$APP.app/Contents/Resources/install-fanhelper.sh"
# The bundle ID stays “local.topbar”: permissions (Accessibility, Screen Recording)
# and saved menu bar positions are tied to it.
cat > "$APP.app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>$APP</string>
  <key>CFBundleIdentifier</key><string>local.topbar</string>
  <key>CFBundleName</key><string>$APP</string>
  <key>CFBundleDisplayName</key><string>$APP</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSUIElement</key><true/>
  <key>NSUserNotificationAlertStyle</key><string>alert</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Shows the battery level of connected Bluetooth devices (headphones, mouse, keyboard) in the energy menu.</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
EOF
# Sign with a fixed certificate so macOS recognizes the granted permissions
# (Accessibility, Screen Recording) after every build.
# Without the certificate, the app is signed ad hoc as a fallback.
IDENTITY="TopBar Dev"
if security find-identity -p codesigning | grep -q "\"$IDENTITY\""; then
  codesign --force --sign "$IDENTITY" "$APP.app/Contents/Resources/fanhelper"
  codesign --force --sign "$IDENTITY" "$APP.app"
else
  echo "Note: certificate “$IDENTITY” not found – signing ad hoc, permissions are lost with every build."
  codesign --force --sign - "$APP.app/Contents/Resources/fanhelper"
  codesign --force --sign - "$APP.app"
fi
echo "Done: $(pwd)/$APP.app ($VERSION)"
# Release ZIP: ./build.sh zip
if [ "$1" = zip ]; then
  rm -f "$APP.zip"
  ditto -c -k --keepParent "$APP.app" "$APP.zip"
  echo "ZIP: $(pwd)/$APP.zip"
fi
