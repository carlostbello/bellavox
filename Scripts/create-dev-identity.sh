#!/bin/bash
# Creates a self-signed "BellaVox Dev" code-signing identity in the login keychain.
# usage: Scripts/create-dev-identity.sh
#
# Why: macOS ties the Accessibility grant to the app's designated requirement. An ad-hoc
# signature changes on every build, so the grant goes stale. Signing with this identity pins
# the requirement to the certificate (`certificate leaf = H"..."`), so one grant survives
# every rebuild. make-app.sh picks this identity up automatically when it exists.
#
# No administrator rights are needed: the identity goes into your own login keychain and is
# not added to the system trust settings. `security find-identity` will list it as
# CSSMERR_TP_NOT_TRUSTED, which is expected; codesign and TCC still accept it for local builds.
# The certificate never leaves this Mac; repeat the script on each Mac you build on.
set -euo pipefail

NAME="BellaVox Dev"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -p codesigning 2>/dev/null | grep -q "\"$NAME\""; then
    echo "OK: \"$NAME\" already exists in your keychain. Nothing to do."
    exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cat > "$work/cfg" <<EOF
[req]
distinguished_name=dn
prompt=no
x509_extensions=ext
[dn]
CN=$NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF

# /usr/bin/openssl is Apple's LibreSSL; its PKCS#12 output imports without -legacy flags.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$work/key.pem" -out "$work/cert.pem" -config "$work/cfg" 2>/dev/null
pass="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -name "$NAME" -inkey "$work/key.pem" -in "$work/cert.pem" \
    -out "$work/id.p12" -passout "pass:$pass"

# -T lets codesign use the private key without a keychain prompt on every build.
security import "$work/id.p12" -k "$KEYCHAIN" -P "$pass" -T /usr/bin/codesign >/dev/null

security find-identity -p codesigning | grep "\"$NAME\""
echo "OK: created \"$NAME\". Scripts/make-app.sh now signs with it by default."
