#!/bin/bash
set -e

# Creates a self-signed code-signing certificate in the login keychain so
# bundle.sh can give the app a stable code identity. TCC keys Accessibility and
# Microphone grants to that identity, so without it every rebuild looks like a
# new app and the permission has to be granted again.

IDENTITY="${SIGN_IDENTITY:-kbdcmd-dev}"
LOGIN_KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if /usr/bin/security find-identity -v -p codesigning | grep -Fq -- "\"$IDENTITY\""; then
  echo "Signing identity '${IDENTITY}' already exists."
  exit 0
fi

umask 077
TMPDIR_CERT=$(mktemp -d)
trap 'rm -rf "${TMPDIR_CERT}"' EXIT

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd -P)"
echo "Generating self-signed code-signing certificate '${IDENTITY}'..."
echo "Choose Allow if Keychain asks to sign the certificate, then approve certificate trust."
/usr/bin/xcrun swiftc -suppress-warnings "${SCRIPT_DIR}/scripts/SigningIdentity.swift" -o "${TMPDIR_CERT}/enroll"
"${TMPDIR_CERT}/enroll" "${IDENTITY}" "${LOGIN_KEYCHAIN}" "${TMPDIR_CERT}/certificate.der"

echo "Done. '${IDENTITY}' is ready; run 'make build'."
echo "If Keychain prompts for access during a build, choose Allow for that build."
