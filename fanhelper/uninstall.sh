#!/bin/sh
# Entfernt den Lüfter-Helfer (als root ausführen). Die Lüfter gehen dabei auf Automatik.
LABEL=local.topbar.fanhelper
launchctl bootout system/$LABEL 2>/dev/null
rm -f /Library/LaunchDaemons/$LABEL.plist /Library/PrivilegedHelperTools/$LABEL
