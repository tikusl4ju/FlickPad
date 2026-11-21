#!/bin/zsh
# Builds dist/FlickPad.dmg: the app next to an Applications shortcut, to install
# by dragging. The first launch from Applications sets up the login agent.
set -e
cd "$(dirname "$0")/.."

./scripts/build.sh

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist 2>/dev/null || echo "")
DMG="dist/FlickPad${VERSION:+-$VERSION}.dmg"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

ditto build/FlickPad.app "$STAGE/FlickPad.app"
ln -s /Applications "$STAGE/Applications"

mkdir -p dist
rm -f "$DMG"
hdiutil create -volname FlickPad -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
echo "packaged $DMG"
