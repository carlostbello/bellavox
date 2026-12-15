#!/bin/bash
# Synthetic root only. Never read the login user's settings or vocabulary.
set -eu
tool=${1:?Pass the path to lvtool}
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export LV_DATA_DIR="$root"
"$tool" settings get labs.speakerphone | grep -qx false
"$tool" vocabulary list | grep -qx '\[\]'
test ! -e "$root/Config"
mkdir "$root/Config"
printf '%s' '{"schemaVersion":1,"payload":{"offerToRecordCalls":false,"autoExportFolderPath":"sensitive-fixture"}}' > "$root/Config/settings.json"
printf '%s' '{"schemaVersion":1,"payload":[{"replacement":"BellaVox","heard":"bella box"}]}' > "$root/Config/dictionary.json"
before=$(shasum "$root"/Config/*)
printf "bella box" | "$tool" process --app com.example.test | grep -qx BellaVox
"$tool" settings get meetings.offer | grep -qx false
"$tool" settings list > "$root/settings-output"
if grep -q sensitive-fixture "$root/settings-output"; then exit 1; fi
"$tool" vocabulary list --csv > "$root/entries.csv"
grep -q 'BellaVox,bella box' "$root/entries.csv"
"$tool" vocabulary check "$root/entries.csv" | grep -q '"entries":1'
test "$before" = "$(shasum "$root"/Config/*)"
printf '%s' '{"schemaVersion":999,"payload":[]}' > "$root/Config/dictionary.json"
if "$tool" vocabulary list 2>/dev/null; then exit 1; else test "$?" = 6; fi
echo 'Offline settings and vocabulary checks passed'
