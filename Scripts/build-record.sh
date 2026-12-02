#!/bin/bash
# Emit BUILD-RECORD.json for the candidate on stdout.
# usage: Scripts/build-record.sh [BellaVox.app | binary] > build/BUILD-RECORD.json
# Records: git SHA and dirty state, OS (sw_vers), hardware (uname -m, hw.model), toolchain
# (swift --version, xcodebuild -version if present), binary SHA-256, manifest SHA-256 (repo copy
# and bundled copy), assetSetId and approval status, entitlements and signing summary.
set -euo pipefail

cd "$(dirname "$0")/.."

target="${1:-build/BellaVox.app}"
bin="$target"
bundled_manifest=""
if [ -d "$target" ]; then
    app_executable="$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$target/Contents/Info.plist")"
    bin="$target/Contents/MacOS/$app_executable"
    bundled_manifest="$target/Contents/Resources/ModelManifest.json"
fi

sha() { if [ -f "$1" ]; then shasum -a 256 "$1" | awk '{print $1}'; else echo ""; fi; }

export BR_GIT_SHA="$(git rev-parse HEAD)"
export BR_GIT_DIRTY="$([ -n "$(git status --porcelain)" ] && echo true || echo false)"
export BR_OS_PRODUCT="$(sw_vers -productVersion)"
export BR_OS_BUILD="$(sw_vers -buildVersion)"
export BR_ARCH="$(uname -m)"
export BR_HW_MODEL="$(sysctl -n hw.model 2>/dev/null || echo unknown)"
export BR_SWIFT_VERSION="$(swift --version 2>&1 | head -n 1)"
export BR_XCODE_VERSION="$(xcodebuild -version 2>/dev/null | tr '\n' ' ' || true)"
export BR_BINARY_PATH="$bin"
export BR_BINARY_SHA256="$(sha "$bin")"
export BR_MANIFEST_SHA256="$(sha Support/ModelManifest.json)"
export BR_BUNDLED_MANIFEST_SHA256="$( [ -n "$bundled_manifest" ] && sha "$bundled_manifest" || echo "")"
export BR_NOTICES_SHA256="$(sha Support/ThirdPartyNotices.md)"
export BR_ENTITLEMENTS="$( [ -d "$target" ] && codesign -d --entitlements - --xml "$target" 2>/dev/null | tr -d '\n' || echo "")"
export BR_SIGNATURE="$( [ -d "$target" ] && codesign -dv "$target" 2>&1 | grep -E '^(Authority|Identifier|TeamIdentifier|Signature|flags|CodeDirectory)' | tr '\n' ';' || echo "")"
export BR_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

/usr/bin/python3 -I - <<'PY'
import json, os
e = os.environ
manifest = {}
try:
    with open("Support/ModelManifest.json") as f:
        m = json.load(f)
    manifest = {
        "assetSetId": m.get("assetSetId"),
        "approvalStatus": m.get("approvalStatus"),
        "components": [
            {"id": c.get("id"), "repo": c.get("source", {}).get("repo"),
             "revision": c.get("source", {}).get("revision"), "files": len(c.get("files", [])),
             "bytes": sum(int(x.get("bytes", 0)) for x in c.get("files", []))}
            for c in m.get("components", [])
        ],
    }
except Exception as exc:  # record the failure rather than hiding it
    manifest = {"error": type(exc).__name__}
record = {
    "recordedAt": e["BR_DATE"],
    "git": {"sha": e["BR_GIT_SHA"], "dirty": e["BR_GIT_DIRTY"] == "true"},
    "host": {"macOS": e["BR_OS_PRODUCT"], "build": e["BR_OS_BUILD"], "arch": e["BR_ARCH"], "model": e["BR_HW_MODEL"]},
    "toolchain": {"swift": e["BR_SWIFT_VERSION"], "xcode": e["BR_XCODE_VERSION"].strip()},
    "binary": {"path": e["BR_BINARY_PATH"], "sha256": e["BR_BINARY_SHA256"]},
    "manifest": {"sha256": e["BR_MANIFEST_SHA256"], "bundledSha256": e["BR_BUNDLED_MANIFEST_SHA256"], **manifest},
    "noticesSha256": e["BR_NOTICES_SHA256"],
    "entitlements": e["BR_ENTITLEMENTS"],
    "signature": e["BR_SIGNATURE"],
    "modelHashesVerified": "run `lvtool assets verify` on the runner and attach its output; this record does not hash weights",
}
print(json.dumps(record, indent=2, sort_keys=True))
PY
