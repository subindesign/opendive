#!/usr/bin/env bash
# Install OpenDive.app from the latest GitHub release.
#
#   curl -fsSL https://raw.githubusercontent.com/subindesign/opendive/main/scripts/install.sh | sh
#
# Env: OPENDIVE_DEST (default /Applications)
set -euo pipefail

REPO="subindesign/opendive"
DEST="${OPENDIVE_DEST:-/Applications}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

API="https://api.github.com/repos/$REPO/releases/latest"
echo "== latest release"
JSON="$(curl -fsSL -H 'accept: application/vnd.github+json' "$API")"
read -r NAME URL < <(
  printf '%s' "$JSON" | python3 -c '
import json, sys
d = json.load(sys.stdin)
dmgs = [a for a in d.get("assets", []) if str(a.get("name", "")).endswith(".dmg")]
if dmgs:
    print(dmgs[0]["name"], dmgs[0]["browser_download_url"])
'
)
if [ -z "${URL:-}" ]; then
  echo "no DMG asset in the latest release" >&2
  exit 1
fi

echo "== download $NAME"
curl -fsSL -o "$TMP/$NAME" "$URL"

if ! curl -fsSL -o "$TMP/$NAME.sha256" "${URL}.sha256"; then
  echo "no .sha256 published next to $NAME — refusing to install an unverified download" >&2
  exit 1
fi
echo "== verify sha256"
(cd "$TMP" && shasum -a 256 -c "$NAME.sha256")

echo "== mount + copy"
hdiutil attach "$TMP/$NAME" -nobrowse -quiet -mountpoint "$TMP/mnt"
cp -R "$TMP/mnt/OpenDive.app" "$DEST/OpenDive.app"
hdiutil detach "$TMP/mnt" -quiet

echo "== verify signature"
codesign --verify --deep --strict --verbose=2 "$DEST/OpenDive.app"
spctl --assess --type execute --verbose=2 "$DEST/OpenDive.app"

echo "== installed $DEST/OpenDive.app"
echo "open $DEST/OpenDive.app"
