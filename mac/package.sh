#!/bin/bash
# Builds a Release "Portkey Host.app" and wraps it in dist/Portkey.dmg (drag to Applications).
# Signing uses the local "Portkey Local Signing" identity; the first build may show a keychain prompt (Always Allow).
set -euo pipefail
cd "$(dirname "$0")"
command -v xcodegen >/dev/null && xcodegen generate >/dev/null
xcodebuild -project Portkey.xcodeproj -scheme PortkeyHost -configuration Release -derivedDataPath build-release -quiet build
APP="build-release/Build/Products/Release/Portkey Host.app"
codesign --verify --deep --strict "$APP"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
mkdir -p dist
rm -f dist/Portkey.dmg
hdiutil create -volname "Portkey" -srcfolder "$STAGE" -ov -format UDZO dist/Portkey.dmg >/dev/null
rm -rf "$STAGE"
echo "dist/Portkey.dmg ($(du -h dist/Portkey.dmg | cut -f1))"
