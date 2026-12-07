#!/bin/sh
# Baut MacOsWithBlackjackAndHookers.app (cgo ist für Cocoa/IOKit nötig).
set -e
cd "$(dirname "$0")"
APP=MacOsWithBlackjackAndHookers
rm -rf "$APP.app"
mkdir -p "$APP.app/Contents/MacOS" "$APP.app/Contents/Resources"
CGO_ENABLED=1 go build -ldflags="-s -w" -o "$APP.app/Contents/MacOS/$APP" .
# Lüfter-Helfer (läuft als root, siehe fanhelper/fanhelper.c)
clang -O2 -Wall -framework IOKit -o "$APP.app/Contents/Resources/fanhelper" fanhelper/fanhelper.c
cp fanhelper/install.sh "$APP.app/Contents/Resources/install-fanhelper.sh"
# Die Bundle-ID bleibt „local.topbar“: Rechte (Bedienungshilfen, Bildschirmaufnahme)
# und gespeicherte Menüleisten-Positionen hängen an ihr.
cat > "$APP.app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>$APP</string>
  <key>CFBundleIdentifier</key><string>local.topbar</string>
  <key>CFBundleName</key><string>$APP</string>
  <key>CFBundleDisplayName</key><string>$APP</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
EOF
# Mit festem Zertifikat signieren, damit macOS die erteilten Rechte
# (Bedienungshilfen, Bildschirmaufnahme) nach jedem Build wiedererkennt.
# Fehlt das Zertifikat, wird behelfsmäßig („ad hoc“) signiert.
IDENTITY="TopBar Dev"
if security find-identity -p codesigning | grep -q "\"$IDENTITY\""; then
  codesign --force --sign "$IDENTITY" "$APP.app/Contents/Resources/fanhelper"
  codesign --force --sign "$IDENTITY" "$APP.app"
else
  echo "Hinweis: Zertifikat „$IDENTITY“ fehlt – signiere ad hoc, Rechte gehen bei jedem Build verloren."
  codesign --force --sign - "$APP.app/Contents/Resources/fanhelper"
  codesign --force --sign - "$APP.app"
fi
echo "Fertig: $(pwd)/$APP.app"
