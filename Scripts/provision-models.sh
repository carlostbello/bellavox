#!/bin/bash
# Provision the pinned model files listed in ModelManifest.json. APPROVED MACHINE ONLY.
#
# This is the only script in the repository that touches the network. It must run only on a
# machine approved for model provisioning, with explicit authorization, never on an end-user Mac
# and never from the app. It fetches exactly the files the manifest lists, at the pinned
# revisions, and nothing else:
#
#   https://huggingface.co/<repo>/resolve/<revision>/<path>
#
# For every file it enforces the manifest byte size and SHA-256, refuses Git LFS pointer stubs,
# and only after a whole component verifies does it move `<staging>/<directory>/` into
# `<dest>/<directory>/` (keeping the previous copy until the move succeeds). It never fetches a
# branch name, never runs repository scripts, and needs no git, Python packages or HF CLI
# (system python3 is used only to parse the manifest).
#
# usage:
#   Scripts/provision-models.sh --i-am-approved [--manifest Support/ModelManifest.json]
#                               [--dest <models root>] [--kind asr|diarizer|all]
#
#   --dest defaults to $LV_MODELS_DIR, else ~/Library/Application Support/LocalVoice/Models.
#
# Afterwards run: LV_MODELS_DIR=<dest> swift run -c release lvtool assets verify
set -euo pipefail

cd "$(dirname "$0")/.."

APPROVED=0
MANIFEST="Support/ModelManifest.json"
DEST="${LV_MODELS_DIR:-$HOME/Library/Application Support/LocalVoice/Models}"
KIND="all"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --i-am-approved) APPROVED=1; shift ;;
        --manifest) MANIFEST="$2"; shift 2 ;;
        --dest) DEST="$2"; shift 2 ;;
        --kind) KIND="$2"; shift 2 ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        *) echo "error: unknown argument $1" >&2; exit 64 ;;
    esac
done

if [ "$APPROVED" -ne 1 ]; then
    echo "refusing: this script downloads model weights and may run only on an approved provisioning" >&2
    echo "machine with explicit authorization. Re-run with --i-am-approved if that applies." >&2
    exit 64
fi
case "$KIND" in asr|diarizer|all) ;; *) echo "error: --kind must be asr, diarizer or all" >&2; exit 64 ;; esac
if [ ! -f "$MANIFEST" ]; then echo "error: manifest not found: $MANIFEST" >&2; exit 64; fi

# Parse and validate the manifest into tab-separated rows:
# kind  id  repo  revision  directory  path  bytes  sha256
ROWS="$(/usr/bin/python3 -I - "$MANIFEST" "$KIND" <<'PY'
import json, re, sys
manifest_path, kind_filter = sys.argv[1], sys.argv[2]
with open(manifest_path) as f:
    m = json.load(f)
if m.get("schemaVersion") != 1 or m.get("platform", {}).get("architecture") != "arm64":
    sys.exit("manifest: unsupported schemaVersion or architecture")
safe = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9._-]*$")
repo_re = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$")
rev_re = re.compile(r"^[0-9a-f]{40}$")
sha_re = re.compile(r"^[0-9a-f]{64}$")
for c in m["components"]:
    if kind_filter != "all" and c["kind"] != kind_filter:
        continue
    repo, rev, directory = c["source"]["repo"], c["source"]["revision"], c["directory"]
    if not repo_re.match(repo): sys.exit("manifest: bad repo " + repo)
    if not rev_re.match(rev): sys.exit("manifest: revision must be a 40-hex commit, got " + rev)
    if not safe.match(directory): sys.exit("manifest: unsafe directory " + directory)
    seen = set()
    for e in c["files"]:
        p = e["path"]
        parts = p.split("/")
        if p.startswith("/") or any(not safe.match(x) for x in parts): sys.exit("manifest: unsafe path " + p)
        if p.lower() in seen: sys.exit("manifest: duplicate path " + p)
        seen.add(p.lower())
        if not sha_re.match(e["sha256"]): sys.exit("manifest: bad sha256 for " + p)
        if int(e["bytes"]) < 0: sys.exit("manifest: bad size for " + p)
        print("\t".join([c["kind"], c["id"], repo, rev, directory, p, str(int(e["bytes"])), e["sha256"]]))
PY
)"
if [ -z "$ROWS" ]; then echo "error: no files selected" >&2; exit 1; fi

mkdir -p "$DEST"
chmod 0700 "$DEST"
STAGING="$(mktemp -d "$DEST/.provision-staging.XXXXXX")"
cleanup() { rm -rf "$STAGING"; }
trap cleanup EXIT
REPORT="$STAGING/provisioning-report.txt"
{
    echo "manifest: $MANIFEST"
    echo "manifest-sha256: $(shasum -a 256 "$MANIFEST" | awk '{print $1}')"
    echo "date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$REPORT"

fail() { echo "FAIL: $*" >&2; exit 4; }

# 1. Fetch and verify every selected file into staging.
while IFS=$'\t' read -r kind id repo rev directory path bytes sha; do
    out="$STAGING/$directory/$path"
    mkdir -p "$(dirname "$out")"
    url="https://huggingface.co/$repo/resolve/$rev/$path"
    echo "fetch $id: $path ($bytes bytes)"
    curl --fail --location --silent --show-error --proto '=https' --proto-redir '=https' --tlsv1.2 \
         --retry 3 --max-redirs 5 --output "$out" "$url"
    prefix="$(head -c 64 "$out" | LC_ALL=C tr -d '\000')"
    case "$prefix" in
        *git-lfs.github.com/spec*) fail "$id: $path is a Git LFS pointer stub, not the file" ;;
    esac
    actual_bytes="$(stat -f %z "$out")"
    [ "$actual_bytes" = "$bytes" ] || fail "$id: $path size $actual_bytes, expected $bytes"
    actual_sha="$(shasum -a 256 "$out" | awk '{print $1}')"
    [ "$actual_sha" = "$sha" ] || fail "$id: $path sha256 $actual_sha, expected $sha"
    chmod 0600 "$out"
    printf '%s  %s  %s/%s\n' "$actual_sha" "$actual_bytes" "$directory" "$path" >> "$REPORT"
done <<< "$ROWS"

# 2. Publish each verified component directory.
for directory in $(printf '%s\n' "$ROWS" | cut -f5 | sort -u); do
    target="$DEST/$directory"
    previous=""
    if [ -e "$target" ]; then
        previous="$DEST/.previous-$directory-$$"
        mv "$target" "$previous"
    fi
    if ! mv "$STAGING/$directory" "$target"; then
        if [ -n "$previous" ]; then mv "$previous" "$target"; fi
        fail "could not publish $directory"
    fi
    if [ -n "$previous" ]; then rm -rf "$previous"; fi
    echo "published $target"
done

cp "$REPORT" "$DEST/provisioning-report-$(date -u +%Y%m%dT%H%M%SZ).txt"
echo "done. Verify with: LV_MODELS_DIR=\"$DEST\" swift run -c release lvtool assets verify"
