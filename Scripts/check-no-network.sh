#!/bin/bash
# No-network / no-content-logging gate.
#
# 1. Source gate over Sources/: network, socket, web, updater and telemetry APIs are banned in
#    every target (lvtool included).
# 2. Logging gate over Sources/ except Sources/lvtool: print(, debugPrint(, NSLog( are banned
#    (library and app code log through os.Logger with content-free messages only).
#    Comment lines (starting with //, /// or *) are ignored by both gates.
# 3. Optional binary gate: `Scripts/check-no-network.sh <BellaVox.app | binary>` also checks
#    `nm -u` for imported network symbols and `otool -L` for network frameworks, for every
#    executable in Contents/MacOS (BellaVox and the bundled lvtool).
#
# usage: Scripts/check-no-network.sh [BellaVox.app | binary]
set -euo pipefail

cd "$(dirname "$0")/.."

status=0

NETWORK_PATTERN='URLSession|NSURLConnection|NSURLRequest|URLRequest|NWConnection|NWListener|NWBrowser|NWPathMonitor|import[[:space:]]+Network([^A-Za-z0-9_]|$)|CFSocket|CFStream|CFHTTP|getaddrinfo|gethostbyname|(^|[^A-Za-z0-9_])socket\(|(^|[^A-Za-z0-9_.])connect\(|WebKit|WKWebView|Sparkle|Sentry|Firebase|Telemetry|Analytics'
LOGGING_PATTERN='(^|[^A-Za-z0-9_])(print|debugPrint|NSLog)\('

# Drop grep hits whose source text is a comment.
strip_comments() {
    awk -F: '{
        line = $0
        sub(/^[^:]*:[0-9]+:/, "", line)
        sub(/^[[:space:]]+/, "", line)
        if (line ~ /^(\/\/|\*|\/\*)/) next
        print $0
    }'
}

echo "== source gate: network APIs (Sources/)"
hits="$(grep -rnE --include='*.swift' --include='*.c' --include='*.h' --include='*.m' "$NETWORK_PATTERN" Sources/ | strip_comments || true)"
if [ -n "$hits" ]; then
    printf '%s\n' "$hits" >&2
    echo "FAIL: network-capable API referenced in Sources/" >&2
    status=1
fi

echo "== source gate: content logging (Sources/ except lvtool)"
hits="$(grep -rnE --include='*.swift' "$LOGGING_PATTERN" Sources/ | grep -v '^Sources/lvtool/' | strip_comments || true)"
if [ -n "$hits" ]; then
    printf '%s\n' "$hits" >&2
    echo "FAIL: print/debugPrint/NSLog in a library or app target" >&2
    status=1
fi

echo "== entitlements gate"
if grep -nE 'com\.apple\.security\.network\.(client|server)' Support/LocalVoice.entitlements; then
    echo "FAIL: network entitlement present" >&2
    status=1
fi

if [ "$#" -ge 1 ]; then
    target="$1"
    bins=()
    if [ -d "$target" ]; then
        app_executable="$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$target/Contents/Info.plist")"
        bins=("$target/Contents/MacOS/$app_executable" "$target/Contents/MacOS/lvtool")
    else
        bins=("$target")
    fi
    SYMBOL_PATTERN='^_(socket|connect|bind|listen|accept|sendto|recvfrom|getaddrinfo|gethostbyname|CFSocket[A-Za-z]*|CFStreamCreatePairWithSocket[A-Za-z]*|CFHTTP[A-Za-z]*|nw_[A-Za-z_]*)$|NSURLSession|NSURLConnection|WKWebView'
    for bin in "${bins[@]}"; do
        if [ ! -f "$bin" ]; then
            echo "FAIL: binary not found: $bin" >&2
            exit 1
        fi
        echo "== binary gate: imported symbols ($bin)"
        hits="$(nm -u "$bin" | grep -E "$SYMBOL_PATTERN" || true)"
        if [ -n "$hits" ]; then
            printf '%s\n' "$hits" >&2
            echo "FAIL: network symbols imported by $bin" >&2
            status=1
        fi
        echo "== binary gate: linked frameworks ($bin)"
        hits="$(otool -L "$bin" | grep -E 'Network\.framework|WebKit\.framework|libcurl|CFNetwork\.framework' || true)"
        if [ -n "$hits" ]; then
            printf '%s\n' "$hits" >&2
            echo "FAIL: network framework linked directly by $bin" >&2
            status=1
        fi
    done
fi

if [ "$status" -eq 0 ]; then echo "OK: no network APIs or content logging found"; fi
exit "$status"
