#!/bin/sh
# Installs the fan helper as a LaunchDaemon. Runs as root (the app asks via the
# macOS password dialog). Usage: install.sh <path to fanhelper in the app bundle>
set -e
LABEL=local.topbar.fanhelper
DEST=/Library/PrivilegedHelperTools/$LABEL
PLIST=/Library/LaunchDaemons/$LABEL.plist

launchctl bootout system/$LABEL 2>/dev/null || true
install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools
# Copy to a root-owned location: the helper in the app bundle is writable by the user.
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
