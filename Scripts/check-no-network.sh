#!/bin/bash
# No-network / no-content-logging gate.
#
# 1. Source gate over Sources/: network, socket, web, updater and telemetry APIs are banned in
#    every target (lvtool included), with one pinned model downloader exception.
# 2. Logging gate over Sources/ except Sources/lvtool: print(, debugPrint(, NSLog( are banned
#    (library and app code log through os.Logger with content-free messages only).
#    Comment lines (starting with //, /// or *) are ignored by both gates.
# 3. Optional binary gate: `Scripts/check-no-network.sh <BellaVox.app | binary>` also checks
#    `nm -u` for imported network symbols and `otool -L` for network frameworks, for every
#    executable in Contents/MacOS (BellaVox and the bundled lvtool). These two may import
#    the specific Foundation symbols used by the shared downloader.
#
# usage: Scripts/check-no-network.sh [BellaVox.app | binary]
set -euo pipefail

cd "$(dirname "$0")/.."

status=0

SESSION_PATTERN='URLSession|NSURLRequest|URLRequest'
NETWORK_PATTERN='NSURLConnection|NWConnection|NWListener|NWBrowser|NWPathMonitor|import[[:space:]]+Network([^A-Za-z0-9_]|$)|CFSocket|CFStream|CFHTTP|getaddrinfo|gethostbyname|(^|[^A-Za-z0-9_])socket\(|(^|[^A-Za-z0-9_.])connect\(|WebKit|WKWebView|Sparkle|Sentry|Firebase|Telemetry|Analytics'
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

# Verify that the complete set of session/request references is exactly the one approved file.
# Every other network pattern above is still checked in the downloader source too.
downloader='Sources/LVModelAssets/ModelDownloader.swift'
session_hits="$(grep -rnE --include='*.swift' --include='*.c' --include='*.h' --include='*.m' "$SESSION_PATTERN" Sources/ | strip_comments || true)"
session_files="$(printf '%s\n' "$session_hits" | cut -d: -f1 | LC_ALL=C sort -u)"
if [ "$session_files" != "$downloader" ]; then
    printf '%s\n' "$session_hits" >&2
    echo "FAIL: Foundation session/request APIs may appear only in $downloader" >&2
    status=1
fi
echo "== network exception: $downloader only. Pinned HTTPS resolve URLs on huggingface.co or HF_ENDPOINT. HTTPS redirects stay on the original host, or from huggingface.co may use hf.co and its subdomains, up to 5 hops."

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
    SYMBOL_PATTERN='^_(socket|connect|bind|listen|accept|sendto|recvfrom|getaddrinfo|gethostbyname|CFSocket[A-Za-z]*|CFStreamCreatePairWithSocket[A-Za-z]*|CFHTTP[A-Za-z]*|nw_[A-Za-z_]*)$|NSURLConnection|WKWebView'
    SESSION_SYMBOL_PATTERN='NSURLSession|NSURLRequest|URLRequest'
    ALLOWED_SESSION_SYMBOLS='^(_OBJC_CLASS_\$_NSURLSession(Configuration)?|_\$s10Foundation10URLRequestV(19_bridgeToObjectiveCSo12NSURLRequestCyF|36_unconditionallyBridgeFromObjectiveCyACSo12NSURLRequestCSgFZ|3url11cachePolicy15timeoutIntervalAcA3URLV_So017NSURLRequestCacheE0VSdtcfC|3urlAA3URLVSgvg|8setValue_18forHTTPHeaderFieldySSSg_SStF|Ma|Mn))$'
    for bin in "${bins[@]}"; do
        if [ ! -f "$bin" ]; then
            echo "FAIL: binary not found: $bin" >&2
            exit 1
        fi
        echo "== binary gate: imported symbols ($bin)"
        undefined_symbols="$(nm -u "$bin")"
        hits="$(printf '%s\n' "$undefined_symbols" | grep -E "$SYMBOL_PATTERN" || true)"
        if [ -n "$hits" ]; then
            printf '%s\n' "$hits" >&2
            echo "FAIL: network symbols imported by $bin" >&2
            status=1
        fi
        session_symbols="$(printf '%s\n' "$undefined_symbols" | grep -E "$SESSION_SYMBOL_PATTERN" || true)"
        case "${bin##*/}" in
            BellaVox|lvtool)
                session_symbols="$(printf '%s\n' "$session_symbols" | grep -Ev "$ALLOWED_SESSION_SYMBOLS" || true)"
                ;;
        esac
        if [ -n "$session_symbols" ]; then
            printf '%s\n' "$session_symbols" >&2
            echo "FAIL: unapproved Foundation session symbols imported by $bin" >&2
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

if [ "$status" -eq 0 ]; then echo "OK: only the pinned model download network exception is present, and no content logging was found"; fi
exit "$status"
