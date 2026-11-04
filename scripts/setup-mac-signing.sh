#!/usr/bin/env bash
# Once per Mac (or CI runner): puts a Developer ID Application certificate and its private key in a keychain of their own, for
# scripts/release-mac.sh. The keychain's password is random and kept in a file beside it, readable by this user only, so codesign
# reaches the key without a Keychain prompt and the login keychain is not touched.
#
#   scripts/setup-mac-signing.sh KEY.pem CERTIFICATE.cer DIRECTORY
#
# The certificate is made by the Account Holder at developer.apple.com (Certificates › + › Developer ID Application) from a
# certificate signing request of KEY.pem, which this script prints the command for when the certificate is missing. It leaves
# DIRECTORY/signing.keychain-db and DIRECTORY/signing.keychain-password, which release-mac.sh takes as MAC_SIGNING_KEYCHAIN and
# MAC_SIGNING_KEYCHAIN_PASSWORD_FILE.
set -euo pipefail

KEY="${1:?the private key, PEM}"
CERT="${2:?the certificate from developer.apple.com, .cer}"
DIR="${3:?where the keychain goes}"
[[ -f "$KEY" ]] || { echo "no key at $KEY" >&2; exit 1; }
if [[ ! -f "$CERT" ]]; then
    echo "no certificate at $CERT. Make one from this request, as the Account Holder:" >&2
    echo "  openssl req -new -key '$KEY' -subj '/CN=Developer ID/C=US' -out request.csr" >&2
    exit 1
fi

KEYCHAIN="$DIR/signing.keychain-db"
PASSWORD_FILE="$DIR/signing.keychain-password"
mkdir -p "$DIR"
chmod 700 "$DIR"
if [[ ! -f "$PASSWORD_FILE" ]]; then
    (umask 077; openssl rand -hex 32 > "$PASSWORD_FILE")
fi
PASSWORD="$(cat "$PASSWORD_FILE")"
[[ -f "$KEYCHAIN" ]] || security create-keychain -p "$PASSWORD" "$KEYCHAIN"
security unlock-keychain -p "$PASSWORD" "$KEYCHAIN"
# Stays unlocked for six hours at a time, and does not lock on sleep.
security set-keychain-settings -t 21600 "$KEYCHAIN"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
openssl x509 -inform DER -in "$CERT" -out "$WORK/cert.pem" 2>/dev/null || cp "$CERT" "$WORK/cert.pem"
# The key and the certificate have to belong together.
[[ "$(openssl x509 -in "$WORK/cert.pem" -noout -pubkey | openssl sha256)" == \
   "$(openssl pkey -in "$KEY" -pubout | openssl sha256)" ]] || { echo "the certificate is not for this key" >&2; exit 1; }
P12_PASSWORD="$(openssl rand -hex 16)"
openssl pkcs12 -export -legacy -inkey "$KEY" -in "$WORK/cert.pem" -out "$WORK/identity.p12" \
    -passout "pass:$P12_PASSWORD" 2>/dev/null \
    || openssl pkcs12 -export -inkey "$KEY" -in "$WORK/cert.pem" -out "$WORK/identity.p12" -passout "pass:$P12_PASSWORD"
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security
# Lets codesign and Xcode use the key without asking: the partition list is what macOS checks, and only this keychain's
# password, which is in the file, can change it.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PASSWORD" "$KEYCHAIN" > /dev/null

security find-identity -v -p codesigning "$KEYCHAIN"
echo "MAC_SIGNING_KEYCHAIN=$KEYCHAIN"
echo "MAC_SIGNING_KEYCHAIN_PASSWORD_FILE=$PASSWORD_FILE"
