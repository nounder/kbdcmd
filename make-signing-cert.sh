#!/bin/bash
set -e

# Creates a self-signed code-signing certificate in the login keychain so
# bundle.sh can give the app a stable code identity. TCC keys Accessibility and
# Microphone grants to that identity, so without it every rebuild looks like a
# new app and the permission has to be granted again.

IDENTITY="${SIGN_IDENTITY:-kbdcmd-dev}"
LOGIN_KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning | grep -q "$IDENTITY"; then
  echo "Signing identity '${IDENTITY}' already exists."
  exit 0
fi

umask 077
TMPDIR_CERT=$(mktemp -d)
trap 'rm -rf "${TMPDIR_CERT}"' EXIT

cat >"${TMPDIR_CERT}/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no

[dn]
CN = ${IDENTITY}

[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

echo "Generating self-signed code-signing certificate '${IDENTITY}'..."
PASSPHRASE=$(/usr/bin/openssl rand -hex 32)
/usr/bin/openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 \
  -config "${TMPDIR_CERT}/openssl.cnf" \
  -passout fd:3 \
  -keyout "${TMPDIR_CERT}/key.pem" \
  -out "${TMPDIR_CERT}/cert.pem" 3<<<"${PASSPHRASE}" 2>/dev/null

# Use macOS OpenSSL so Keychain can import the PKCS#12 file.
/usr/bin/openssl pkcs12 -export \
  -inkey "${TMPDIR_CERT}/key.pem" \
  -in "${TMPDIR_CERT}/cert.pem" \
  -name "${IDENTITY}" \
  -passin fd:3 -passout fd:4 \
  -out "${TMPDIR_CERT}/bundle.p12" 3<<<"${PASSPHRASE}" 4<<<"${PASSPHRASE}"

echo "Trusting the certificate for code signing in your login keychain..."
security add-trusted-cert -r trustRoot \
  -p codeSign -k "${LOGIN_KEYCHAIN}" \
  "${TMPDIR_CERT}/cert.pem"

# An empty trusted application list requires approval to use the private key.
security import "${TMPDIR_CERT}/bundle.p12" \
  -k "${LOGIN_KEYCHAIN}" \
  -P "${PASSPHRASE}" -x -T ""

echo "Done. '${IDENTITY}' is ready; run 'make build'."
echo "If Keychain prompts for access during a build, choose Allow for that build."
