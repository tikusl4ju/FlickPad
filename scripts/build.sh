#!/bin/zsh
# Builds build/FlickPad.app (ad-hoc signed).
set -e
cd "$(dirname "$0")/.."

APP=build/FlickPad.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -target arm64-apple-macos13 Sources/*.swift -o "$APP/Contents/MacOS/flickpad"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/com.local.flickpad.plist "$APP/Contents/Resources/com.local.flickpad.plist"
# A stable certificate keeps the Accessibility and Input Monitoring grants
# across rebuilds; ad-hoc signatures change with every build.
IDENTITY="FlickPad Local Signing"
if security find-identity -p codesigning | grep -q "\"$IDENTITY\""; then
    codesign --force --sign "$IDENTITY" --identifier com.local.flickpad "$APP"
else
    echo "warning: no \"$IDENTITY\" certificate, signing ad-hoc (permissions reset on every build)"
    codesign --force --sign - --identifier com.local.flickpad "$APP"
fi
echo "built $APP"
