#!/bin/zsh
# Builds, installs to /Applications, and starts the login agent.
set -e
cd "$(dirname "$0")/.."

APP="/Applications/FlickPad.app"
OLD_APP="$HOME/Applications/FlickPad.app"
AGENT="$HOME/Library/LaunchAgents/com.local.flickpad.plist"
LABEL="gui/$(id -u)/com.local.flickpad"

./scripts/build.sh

launchctl bootout "$LABEL" 2>/dev/null || true
pkill -f "FlickPad.app/Contents/MacOS/flickpad" || true
sleep 1

mkdir -p "$HOME/Library/LaunchAgents"
rm -rf "$APP" "$OLD_APP"
ditto build/FlickPad.app "$APP"
sed "s|__APP__|$APP|" Resources/com.local.flickpad.plist > "$AGENT"
# An ad-hoc signed build invalidates the old grants, which then only look enabled.
if codesign -dr - "$APP" 2>&1 | grep -q "certificate leaf"; then :; else
    tccutil reset Accessibility com.local.flickpad || true
    tccutil reset ListenEvent com.local.flickpad || true
fi

launchctl bootstrap "gui/$(id -u)" "$AGENT"
# Make it show up in Spotlight and Launchpad right away.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP"
mdimport "$APP" 2>/dev/null || true
echo "installed $APP"
sleep 2
open "$APP"
echo "Enable FlickPad in System Settings > Privacy & Security > Device Control and Data Access (Accessibility) and Input Monitoring."
open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
