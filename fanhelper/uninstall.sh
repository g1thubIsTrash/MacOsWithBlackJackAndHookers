#!/bin/sh
# Removes the fan helper (run as root). The fans switch back to automatic.
LABEL=local.topbar.fanhelper
launchctl bootout system/$LABEL 2>/dev/null
rm -f /Library/LaunchDaemons/$LABEL.plist /Library/PrivilegedHelperTools/$LABEL
