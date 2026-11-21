#!/bin/bash
# Dependency gate: the package must declare and resolve zero package dependencies.
# usage: Scripts/check-deps.sh
set -euo pipefail

cd "$(dirname "$0")/.."

status=0

# 1. Static: no .package( declarations in the manifest.
if grep -nE '\.package[[:space:]]*\(' Package.swift; then
    echo "FAIL: Package.swift declares a package dependency" >&2
    status=1
fi

# 2. Resolved graph: `swift package show-dependencies` must list nothing.
json="$(swift package show-dependencies --format json)"
count="$(printf '%s' "$json" | /usr/bin/python3 -I -c 'import json,sys; print(len(json.load(sys.stdin).get("dependencies", [])))')"
if [ "$count" != "0" ]; then
    echo "FAIL: resolved dependency graph has $count dependencies" >&2
    printf '%s\n' "$json" >&2
    status=1
fi

# 3. No resolved-pins file should exist for a dependency-free package.
if [ -f Package.resolved ] && grep -q '"identity"' Package.resolved; then
    echo "FAIL: Package.resolved pins packages" >&2
    status=1
fi

if [ "$status" -eq 0 ]; then
    echo "OK: zero package dependencies"
fi
exit "$status"
