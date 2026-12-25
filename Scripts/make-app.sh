#!/bin/bash
# Assemble and sign build/BellaVox.app from the SwiftPM build. Approved Apple Silicon runner only.
#
# usage: Scripts/make-app.sh [release|debug] [signing-identity] [--adhoc] [--skip-build]
#
#   signing-identity  a code-signing identity in the keychain, e.g. "Local Voice Verification"
#                     (a stable self-signed identity keeps TCC grants across rebuilds).
#   --adhoc           sign ad-hoc ("-"). Refused unless passed explicitly: ad-hoc signatures change
#                     the designated requirement every build and silently drop TCC grants.
#   --skip-build      reuse the existing build products.
#
# Environment: LV_SIGNING_IDENTITY (optional keychain identity; defaults to a local "BellaVox Dev" identity when present),
# LV_VERSION (default 0.1.0), LV_BUILD (default: git commit count).
#
# Output bundle (exactly): Contents/{Info.plist, MacOS/{BellaVox, lvtool},
#   Resources/{ModelManifest.json, ThirdPartyNotices.md, AppIcon.icns, Artwork/, Sounds/}, _CodeSignature/}.
# `lvtool` ships beside the app so users can run
#   BellaVox.app/Contents/MacOS/lvtool mcp | search ...
# It is signed (hardened runtime, no entitlements) before the bundle is sealed.
# Artwork is copied directly into Resources and sealed with the app.
set -euo pipefail

cd "$(dirname "$0")/.."

CONFIG="release"
IDENTITY=""
ADHOC=0
SKIP_BUILD=0
POSITIONAL=()
for arg in "$@"; do
    case "$arg" in
        --adhoc) ADHOC=1 ;;
        --skip-build) SKIP_BUILD=1 ;;
        -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
        --*) echo "error: unknown option $arg" >&2; exit 64 ;;
        *) POSITIONAL+=("$arg") ;;
    esac
done
if [ "${#POSITIONAL[@]}" -ge 1 ]; then CONFIG="${POSITIONAL[0]}"; fi
if [ "${#POSITIONAL[@]}" -ge 2 ]; then IDENTITY="${POSITIONAL[1]}"; fi

case "$CONFIG" in
    release|debug) ;;
    *) echo "error: configuration must be release or debug" >&2; exit 64 ;;
esac

if [ -z "$IDENTITY" ]; then
    if [ "$ADHOC" -eq 1 ]; then
        IDENTITY="-"
        echo "warning: ad-hoc signing; TCC grants will not survive a rebuild" >&2
    elif [ -n "${LV_SIGNING_IDENTITY:-}" ]; then
        IDENTITY="$LV_SIGNING_IDENTITY"
    elif security find-identity -p codesigning 2>/dev/null | grep -q '"BellaVox Dev"'; then
        # Local self-signed identity: its leaf certificate keeps TCC grants stable across rebuilds.
        IDENTITY="BellaVox Dev"
    else
        echo "error: run Scripts/create-dev-identity.sh once, pass a signing identity, set LV_SIGNING_IDENTITY, or pass --adhoc." >&2
        exit 64
    fi
fi

if [ "$(uname -m)" != "arm64" ]; then
    echo "error: arm64 host required" >&2
    exit 1
fi

if [ "$SKIP_BUILD" -eq 0 ]; then
    # One build for both executables: each extra `swift build` process can randomly recompile everything under
    # Command Line Tools.
    swift build -c "$CONFIG" --arch arm64 -Xswiftc -warnings-as-errors
fi
BIN_DIR="$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)"
BINARY="$BIN_DIR/BellaVox"
TOOL="$BIN_DIR/lvtool"
for f in "$BINARY" "$TOOL"; do
    if [ ! -f "$f" ]; then
        echo "error: $f not found" >&2
        exit 1
    fi
done

GIT_SHA="$(git rev-parse HEAD)"
if [ -n "$(git status --porcelain)" ]; then GIT_SHA="$GIT_SHA-dirty"; fi
VERSION="${LV_VERSION:-0.1.0}"
BUILD="${LV_BUILD:-$(git rev-list --count HEAD)}"

APP="build/BellaVox.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BINARY" "$APP/Contents/MacOS/BellaVox"
chmod 0755 "$APP/Contents/MacOS/BellaVox"
cp "$TOOL" "$APP/Contents/MacOS/lvtool"
chmod 0755 "$APP/Contents/MacOS/lvtool"
cp Support/ModelManifest.json "$APP/Contents/Resources/ModelManifest.json"
cp Support/ThirdPartyNotices.md "$APP/Contents/Resources/ThirdPartyNotices.md"
cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R Sources/LVBrandAssets/Artwork "$APP/Contents/Resources/Artwork"
cp -R Support/Sounds "$APP/Contents/Resources/Sounds"

sed -e "s|@VERSION@|$VERSION|g" -e "s|@BUILD@|$BUILD|g" -e "s|@GIT_SHA@|$GIT_SHA|g" \
    Support/Info.plist.in > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist"
if grep -q '@[A-Z_]*@' "$APP/Contents/Info.plist"; then
    echo "error: unstamped placeholder in Info.plist" >&2
    exit 1
fi

for exe in BellaVox lvtool; do
    ARCHS="$(lipo -archs "$APP/Contents/MacOS/$exe")"
    if [ "$ARCHS" != "arm64" ]; then
        echo "error: $exe: expected arm64 only, found: $ARCHS" >&2
        exit 1
    fi
done

# Nested code first: lvtool needs no entitlements (stdio MCP server and offline search).
codesign --force --options runtime --timestamp=none \
    --identifier app.localvoice.lvtool \
    --sign "$IDENTITY" "$APP/Contents/MacOS/lvtool"
codesign --force --options runtime --timestamp=none \
    --entitlements Support/LocalVoice.entitlements \
    --sign "$IDENTITY" "$APP"
codesign --verify --strict --verbose=2 "$APP"

echo "built $APP ($CONFIG, $GIT_SHA, signed by: $IDENTITY)"
find "$APP" -type f | sort
