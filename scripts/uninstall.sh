#!/bin/zsh
set -e

APP="/Applications/FlickPad.app"
AGENT="$HOME/Library/LaunchAgents/com.local.flickpad.plist"

launchctl bootout "gui/$(id -u)/com.local.flickpad" 2>/dev/null || true
pkill -f "$APP/Contents/MacOS/flickpad" || true
rm -rf "$APP" "$AGENT"
tccutil reset All com.local.flickpad || true
echo "uninstalled"
