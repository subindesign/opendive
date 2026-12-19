#!/usr/bin/env bash
# Build dist/OpenDive-<version>.dmg and its .sha256 from app/build/OpenDive.app.
#
#   bash scripts/build_dmg.sh
#
# The DMG holds OpenDive.app plus an /Applications symlink (drag to install).
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(sed -n 's/.*CFBundleShortVersionString<\/key><string>\(.*\)<\/string>.*/\1/p' app/Info.plist | head -1)"
if [ -z "$VERSION" ]; then
    VERSION="$(sed -n 's/^__version__ = "\(.*\)"/\1/p' python/opendive/__init__.py)"
fi
APP="app/build/OpenDive.app"
if [ ! -d "$APP" ]; then
    bash scripts/build_app.sh
fi

DIST="dist"
mkdir -p "$DIST"
DMG="$DIST/OpenDive-$VERSION.dmg"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

cp -R "$APP" "$STAGE/OpenDive.app"
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG" "$DMG.sha256"
hdiutil create -quiet -volname "OpenDive $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
(cd "$DIST" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")

echo "Built $DMG"
cat "$DMG.sha256"
