#!/bin/bash
# Provision the pinned model files with the same downloader used by BellaVox.
#
# usage:
#   Scripts/provision-models.sh --i-am-approved [--manifest Support/ModelManifest.json]
#                               [--dest <models root>] [--kind asr|diarizer|all]
#
# --dest defaults to $LV_MODELS_DIR, then ~/Library/Application Support/LocalVoice/Models.
# HF_ENDPOINT optionally selects an HTTPS mirror. Every file is checked against the manifest.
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
        -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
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

exec swift run -c release lvtool assets download --manifest "$MANIFEST" --into "$DEST" --kind "$KIND"
