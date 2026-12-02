#!/bin/bash
# Linkage gate: every Mach-O in the bundle (or the given binary) may link only
# /System/Library/... and /usr/lib/...; no @rpath/@executable_path/@loader_path, no
# Network.framework/WebKit/libcurl, arm64 only, and the bundle holds exactly the expected
# Mach-Os: Contents/MacOS/<CFBundleExecutable> and Contents/MacOS/lvtool.
# usage: Scripts/check-linkage.sh build/BellaVox.app | path/to/binary
set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "usage: $0 <BellaVox.app | binary>" >&2
    exit 64
fi
target="$1"
status=0

binaries=()
if [ -d "$target" ]; then
    app_executable="$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$target/Contents/Info.plist")"
    while IFS= read -r f; do
        case "$(file -b "$f")" in *Mach-O*) binaries+=("$f") ;; esac
    done < <(find "$target" -type f)
    expected="$(printf '%s\n' "$target/Contents/MacOS/$app_executable" "$target/Contents/MacOS/lvtool" | sort)"
    found="$(printf '%s\n' ${binaries[@]+"${binaries[@]}"} | sed '/^$/d' | sort)"
    if [ "$found" != "$expected" ]; then
        echo "FAIL: expected exactly these Mach-Os in the bundle:" >&2
        printf '  %s\n' "$expected" >&2
        echo "found ${#binaries[@]}:" >&2
        if [ "${#binaries[@]}" -gt 0 ]; then printf '  %s\n' "${binaries[@]}" >&2; fi
        status=1
    fi
else
    binaries=("$target")
fi

# ${arr[@]+...} keeps bash 3.2 happy with an empty array under `set -u`.
for bin in ${binaries[@]+"${binaries[@]}"}; do
    echo "== $bin"
    archs="$(lipo -archs "$bin")"
    if [ "$archs" != "arm64" ]; then
        echo "FAIL: architectures '$archs' (arm64 only)" >&2
        status=1
    fi
    # First line of otool -L is the binary itself.
    while IFS= read -r line; do
        lib="$(printf '%s' "$line" | sed -E 's/^[[:space:]]+//; s/ \(compatibility.*$//')"
        [ -z "$lib" ] && continue
        echo "  $lib"
        case "$lib" in
            /System/Library/*|/usr/lib/*) ;;
            *) echo "FAIL: disallowed load path: $lib" >&2; status=1 ;;
        esac
        case "$lib" in
            *Network.framework*|*WebKit.framework*|*libcurl*)
                echo "FAIL: network-capable library linked: $lib" >&2; status=1 ;;
        esac
    done < <(otool -L "$bin" | tail -n +2)
    # An LC_RPATH alone is harmless (SwiftPM may add one); what matters is that no load command
    # above resolves through @rpath, which the case statement already rejects.
    rpaths="$(otool -l "$bin" | grep -c 'LC_RPATH' || true)"
    if [ "$rpaths" != "0" ]; then
        echo "note: LC_RPATH present (no @rpath loads were found above)"
    fi
done

if [ "$status" -eq 0 ]; then echo "OK: linkage limited to /System/Library and /usr/lib"; fi
exit "$status"
