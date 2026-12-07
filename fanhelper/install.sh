#!/bin/sh
# Installiert den Lüfter-Helfer als LaunchDaemon. Läuft als root (die App fragt per
# macOS-Passwortdialog). Aufruf: install.sh <Pfad zum fanhelper im App-Bundle>
set -e
LABEL=local.topbar.fanhelper
DEST=/Library/PrivilegedHelperTools/$LABEL
PLIST=/Library/LaunchDaemons/$LABEL.plist

launchctl bootout system/$LABEL 2>/dev/null || true
install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools
# Kopie nach root-eigenem Ort: Der Helfer im App-Bundle ist vom Benutzer änderbar.
install -o root -g wheel -m 755 "$1" "$DEST"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$DEST</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Background</string>
</dict></plist>
PL
chown root:wheel "$PLIST"
chmod 644 "$PLIST"
launchctl bootstrap system "$PLIST"
