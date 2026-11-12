#!/bin/bash
# Creates a self-signed code-signing identity in a dedicated keychain (not your login keychain),
# so Midframe.app keeps the same code identity across rebuilds and macOS remembers its Screen
# Recording permission. Only needed when you don't have an Apple "Developer ID" certificate.
#
# Undo: security delete-keychain ~/Library/Keychains/midframe-signing.keychain-db
set -euo pipefail

NAME="Midframe Local Signing"
KEYCHAIN="$HOME/Library/Keychains/midframe-signing.keychain-db"
KC_PASS="midframe-local"          # protects only this throwaway signing keychain
P12_PASS="midframe"

if [[ -f "$KEYCHAIN" ]] && security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
    echo "Signing identity \"$NAME\" already exists in $KEYCHAIN"
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/cert.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no
[ dn ]
CN = $NAME
[ ext ]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

# Use the system LibreSSL: its PKCS#12 output is the legacy format macOS's importer accepts
# (Homebrew OpenSSL 3+/4 defaults to AES/PBKDF2, which `security import` rejects).
OPENSSL=/usr/bin/openssl
"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
"$OPENSSL" pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
    -passout "pass:$P12_PASS" -out "$TMP/id.p12"

[[ -f "$KEYCHAIN" ]] || security create-keychain -p "$KC_PASS" "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"            # no auto-lock
security unlock-keychain -p "$KC_PASS" "$KEYCHAIN"
security import "$TMP/id.p12" -k "$KEYCHAIN" -P "$P12_PASS" -T /usr/bin/codesign >/dev/null
# Let codesign use the key without a GUI prompt.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$KEYCHAIN" >/dev/null

echo "Created \"$NAME\" in $KEYCHAIN"
