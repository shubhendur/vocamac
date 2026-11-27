#!/bin/bash
# setup-signing.sh — Create a stable local code-signing identity for VocaMac.
#
# WHY: macOS (TCC) remembers Accessibility / Input Monitoring / Microphone
# grants against the app's *designated requirement*. With ad-hoc signing
# (`codesign --sign -`) that requirement is the binary's cdhash, which changes
# on every build — so every rebuild/reinstall looks like a brand-new app and
# all permissions must be granted again.
#
# Signing with a persistent certificate changes the requirement to
#   identifier "com.vocamac.app" and certificate leaf = H"<cert hash>"
# which is identical across builds, so grants survive rebuilds and reinstalls.
#
# This creates a self-signed code-signing certificate (valid 10 years) in your
# login keychain. It is only used locally; it is NOT a Developer ID and does
# not make the app distributable/notarized. Run once per machine:
#
#   ./scripts/setup-signing.sh
#
# Remove later with:
#   security delete-identity -c "VocaMac Local Signing" ~/Library/Keychains/login.keychain-db

set -euo pipefail

IDENTITY="${VOCAMAC_SIGN_IDENTITY:-VocaMac Local Signing}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-certificate -c "$IDENTITY" "$KEYCHAIN" >/dev/null 2>&1; then
    echo "✅ Signing identity \"$IDENTITY\" already exists — nothing to do."
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/cert.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions    = ext
prompt             = no
[ dn ]
CN = $IDENTITY
[ ext ]
basicConstraints   = critical, CA:false
keyUsage           = critical, digitalSignature
extendedKeyUsage   = critical, codeSigning
EOF

echo "🔐 Creating self-signed code-signing certificate \"$IDENTITY\"..."
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/cert.cnf" 2>/dev/null

PASS="vocamac-$$"
openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -name "$IDENTITY" -out "$TMP/identity.p12" -passout "pass:$PASS" 2>/dev/null

# -T grants codesign access to the private key without a prompt on each build.
security import "$TMP/identity.p12" -k "$KEYCHAIN" -P "$PASS" \
    -T /usr/bin/codesign -T /usr/bin/security

echo "✅ Created. build.sh will now sign VocaMac with \"$IDENTITY\"."
echo "   Rebuild/reinstall once, grant permissions once — they will persist."
