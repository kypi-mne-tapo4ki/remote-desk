#!/bin/bash
# A self-signed "Remote Desk" code signing certificate in the login keychain, once per Mac that builds.
set -euo pipefail
security find-identity -p codesigning | grep -q '"Remote Desk"' && { echo "already there"; exit 0; }
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
openssl req -x509 -newkey rsa:2048 -keyout "$d/key.pem" -out "$d/cert.pem" -days 7300 -nodes -subj "/CN=Remote Desk" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning"
openssl pkcs12 -export -inkey "$d/key.pem" -in "$d/cert.pem" -out "$d/rd.p12" -passout pass:rd
security import "$d/rd.p12" -k ~/Library/Keychains/login.keychain-db -P rd -T /usr/bin/codesign
