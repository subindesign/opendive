#!/bin/bash
# Build OpenDive.app: a menu-bar SwiftUI app (SwiftPM) wrapped in a bundle.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --package-path app
BIN="$(swift build -c release --package-path app --show-bin-path)/OpenDive"

APP="app/build/OpenDive.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/OpenDive"
cp app/Info.plist "$APP/Contents/Info.plist"
if [ -f app/Resources/AppIcon.icns ]; then
    cp app/Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi
if [ -d app/Resources/Frames ]; then
    cp -R app/Resources/Frames "$APP/Contents/Resources/Frames"
fi
if [ -f app/Resources/MenuBarIcon.png ]; then
    cp app/Resources/MenuBarIcon*.png "$APP/Contents/Resources/"
fi
# The planner benchmark picks (ModelOffer.swift reads Contents/Resources).
if [ -f python/opendive/model_picks.json ]; then
    cp python/opendive/model_picks.json "$APP/Contents/Resources/model_picks.json"
fi

# Pick the signing identity:
#   OPENDIVE_SIGN_IDENTITY, else the first "Developer ID Application" identity
#   (what notarisation needs — see scripts/notarize.sh), else the local
#   "OpenDive Dev" certificate (created once in the login keychain: the
#   designated requirement stops being a cdhash, so the macOS privacy grants
#   survive a rebuild), else ad-hoc (grants reset on every rebuild).
IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
IDENTITY="${OPENDIVE_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    IDENTITY="$(printf '%s\n' "$IDENTITIES" \
        | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)"
fi
if [ -z "$IDENTITY" ] && printf '%s\n' "$IDENTITIES" | grep -q '"OpenDive Dev"'; then
    IDENTITY="OpenDive Dev"
fi

case "$IDENTITY" in
    "")
        codesign --force --sign - "$APP"
        echo "note: ad-hoc signed — grant Accessibility/Screen Recording again after each rebuild" >&2
        ;;
    "Developer ID Application:"*)
        # Hardened runtime + a secure timestamp: notarytool requires both.
        codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
        echo "signed with $IDENTITY (hardened runtime)"
        ;;
    *)
        codesign --force --sign "$IDENTITY" "$APP"
        echo "signed with $IDENTITY"
        ;;
esac

echo "Built $APP"
echo "Run: open $APP"
