#!/usr/bin/env bash
# Notarise dist/OpenDive-<version>.dmg with Apple's notary service, staple the
# ticket to the DMG, and refresh its .sha256 (stapling rewrites the file).
#
#   bash scripts/notarize.sh [dist/OpenDive-<version>.dmg]
#
# Credentials — one of:
#   OPENDIVE_NOTARY_PROFILE   a keychain profile from
#                             `xcrun notarytool store-credentials <name>`
#   APPLE_ID + APPLE_TEAM_ID + APPLE_APP_PASSWORD   (an app-specific password)
#
# The app must be signed with a "Developer ID Application" certificate
# (scripts/build_app.sh picks one up when it is in the keychain, or honours
# OPENDIVE_SIGN_IDENTITY); a self-signed OpenDive Dev build is refused because
# notarytool rejects it. Without a Developer ID, ship the DMG with the
# Gatekeeper note in docs/DISTRIBUTION.md instead.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="app/build/OpenDive.app"
if ! codesign -dv --verbose=2 "$APP" 2>&1 | grep -q "Authority=Developer ID Application"; then
    echo "notarize: $APP is not signed with a Developer ID Application certificate" >&2
    echo "  install the certificate, run scripts/build_app.sh, then scripts/build_dmg.sh" >&2
    exit 2
fi

DMG="${1:-}"
if [ -z "$DMG" ]; then
    DMG="$(ls -t dist/OpenDive-*.dmg 2>/dev/null | head -1 || true)"
fi
if [ -z "$DMG" ] || [ ! -f "$DMG" ]; then
    echo "notarize: no DMG found (run scripts/build_dmg.sh first)" >&2
    exit 1
fi

if [ -n "${OPENDIVE_NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$OPENDIVE_NOTARY_PROFILE" --wait
elif [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ] && [ -n "${APPLE_APP_PASSWORD:-}" ]; then
    xcrun notarytool submit "$DMG" \
        --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD" --wait
else
    echo "notarize: no credentials — set OPENDIVE_NOTARY_PROFILE or" >&2
    echo "  APPLE_ID + APPLE_TEAM_ID + APPLE_APP_PASSWORD" >&2
    exit 2
fi

xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
(cd "$(dirname "$DMG")" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "notarised + stapled $DMG"
cat "$DMG.sha256"
