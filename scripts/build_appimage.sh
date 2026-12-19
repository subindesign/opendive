#!/usr/bin/env bash
# Package the built Linux client as an AppImage:
#
#   bash scripts/build_appimage.sh [target/release/opendive-linux]
#
# Writes dist/OpenDive-<version>-<arch>.AppImage + .sha256.
#
# appimagetool: $APPIMAGETOOL, else the pinned 1.9.1 release for this machine's
# architecture, cached in ${XDG_CACHE_HOME:-$HOME/.cache}/opendive. The
# download (and any cached copy) is checked against the pinned SHA-256 before
# it is made executable or run; an unexpected cache file is refused. It runs
# with --appimage-extract-and-run, so no FUSE is needed (CI, Docker).
set -euo pipefail
cd "$(dirname "$0")/.."

APPIMAGETOOL_VERSION="1.9.1"
APPIMAGETOOL_BASE="https://github.com/AppImage/appimagetool/releases/download/$APPIMAGETOOL_VERSION"

# sha256sum on Linux (coreutils, minimal containers), shasum on macOS.
hash_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1"
    else
        shasum -a 256 "$1"
    fi
}

digest_of() {
    hash_of "$1" | awk '{print $1}'
}

BIN="${1:-target/release/opendive-linux}"
if [ ! -x "$BIN" ]; then
    echo "build_appimage: $BIN not found (cargo build -p opendive-linux --release)" >&2
    exit 1
fi

VERSION="$(sed -n 's/.*CFBundleShortVersionString<\/key><string>\(.*\)<\/string>.*/\1/p' app/Info.plist | head -1)"
if [ -z "$VERSION" ]; then
    VERSION="$(sed -n 's/^__version__ = "\(.*\)"/\1/p' python/opendive/__init__.py)"
fi
ARCH="$(uname -m)"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
APPDIR="$STAGE/AppDir"
mkdir -p "$APPDIR/usr/bin"
cp "$BIN" "$APPDIR/usr/bin/opendive-linux"
cp clients/linux/packaging/opendive.desktop "$APPDIR/opendive.desktop"
cp clients/linux/packaging/opendive.png "$APPDIR/opendive.png"
cat > "$APPDIR/AppRun" <<'EOF'
#!/bin/sh
HERE="$(dirname "$(readlink -f "$0")")"
exec "$HERE/usr/bin/opendive-linux" "$@"
EOF
chmod +x "$APPDIR/AppRun"

TOOL="${APPIMAGETOOL:-}"
if [ -z "$TOOL" ]; then
    case "$ARCH" in
        x86_64)
            ASSET="x86_64"
            PINNED_SHA256="ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0"
            ;;
        aarch64)
            ASSET="aarch64"
            PINNED_SHA256="f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158"
            ;;
        armv7l|armhf)
            ASSET="armhf"
            PINNED_SHA256="42b61cba5495d8aaf418a5c9a015a49b85ad92efabcbd3c341f1540440e4e23d"
            ;;
        i686|i386)
            ASSET="i686"
            PINNED_SHA256="7ad9ff47c203aae0149b18f6df9e3018b2e2f470ea644a0413e3ded39e9e3bdb"
            ;;
        *)
            echo "build_appimage: no pinned appimagetool $APPIMAGETOOL_VERSION for arch $ARCH" >&2
            exit 1
            ;;
    esac
    URL="$APPIMAGETOOL_BASE/appimagetool-$ASSET.AppImage"
    CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/opendive"
    TOOL="$CACHE_DIR/appimagetool-$ARCH"
    if [ -e "$TOOL" ] || [ -L "$TOOL" ]; then
        # Refuse anything unexpected: a symlink, a directory, or a file whose
        # hash is not the pinned appimagetool binary.
        if [ -L "$TOOL" ] || [ ! -f "$TOOL" ]; then
            echo "build_appimage: refusing $TOOL: not a regular file" >&2
            exit 1
        fi
        GOT="$(digest_of "$TOOL")"
        if [ "$GOT" != "$PINNED_SHA256" ]; then
            echo "build_appimage: refusing cached $TOOL: sha256 $GOT does not match pinned appimagetool $APPIMAGETOOL_VERSION ($PINNED_SHA256); remove it" >&2
            exit 1
        fi
    else
        mkdir -p "$CACHE_DIR"
        PART="$(mktemp "$CACHE_DIR/appimagetool-$ARCH.XXXXXX")"
        if ! curl -fsSL --proto '=https' --tlsv1.2 -o "$PART" "$URL"; then
            rm -f "$PART"
            echo "build_appimage: could not download appimagetool $APPIMAGETOOL_VERSION from $URL" >&2
            exit 1
        fi
        GOT="$(digest_of "$PART")"
        if [ "$GOT" != "$PINNED_SHA256" ]; then
            rm -f "$PART"
            echo "build_appimage: sha256 mismatch for appimagetool $APPIMAGETOOL_VERSION (got $GOT, want $PINNED_SHA256); refusing to run it" >&2
            exit 1
        fi
        chmod 755 "$PART"
        mv -f "$PART" "$TOOL"
    fi
    # Only a verified file may be made executable.
    if [ ! -x "$TOOL" ]; then
        chmod 755 "$TOOL"
    fi
fi

mkdir -p dist
OUT="dist/OpenDive-$VERSION-$ARCH.AppImage"
rm -f "$OUT" "$OUT.sha256"
ARCH="$ARCH" "$TOOL" --appimage-extract-and-run --no-appstream "$APPDIR" "$OUT"

(cd dist && hash_of "$(basename "$OUT")") > "$OUT.sha256"

echo "Built $OUT"
cat "$OUT.sha256"
