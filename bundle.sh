#!/bin/bash
set -e

APP_NAME="Kbdcmd"
BUNDLE_DIR=".build/${APP_NAME}.app"
CONTENTS_DIR="${BUNDLE_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
TARGET=${TARGET:-release}

# Ad hoc builds are fine for one-off installs, but their identity changes
# with the executable, so the updater requires a certificate-backed build.
SIGN_IDENTITY="${SIGN_IDENTITY:-kbdcmd-dev}"
if [ "$SIGN_IDENTITY" != "-" ] &&
  ! security find-identity -v -p codesigning | grep -Fq -- "$SIGN_IDENTITY"; then
  echo "Signing identity '${SIGN_IDENTITY}' not found; run 'make signing-cert'." >&2
  SIGN_IDENTITY="-"
fi
if [ "$SIGN_IDENTITY" = "-" ]; then
  if [ "${KBDCMD_REQUIRE_CERT:-0}" = "1" ]; then
    echo "A stable signing certificate is required to preserve permissions." >&2
    exit 1
  fi
  echo "Using ad hoc signing. A changed build can require fresh permissions." >&2
fi

echo "Building kbdcmd-app..."
swift build -c "$TARGET" --product kbdcmd-app

echo "Creating app bundle..."
rm -rf "${BUNDLE_DIR}"
mkdir -p "${MACOS_DIR}"
mkdir -p "${RESOURCES_DIR}"

# Copy executable
cp ".build/${TARGET}/kbdcmd-app" "${MACOS_DIR}/${APP_NAME}"

# Copy Info.plist
cp Sources/Desktop/Resources/Info.plist "${CONTENTS_DIR}/Info.plist"

# Copy icon
cp Sources/Desktop/Resources/AppIcon.icns "${RESOURCES_DIR}/AppIcon.icns"
mkdir -p "${RESOURCES_DIR}/Licenses"
cp Sources/MeetingEchoDSP/SpeexDSP/COPYING "${RESOURCES_DIR}/Licenses/SpeexDSP.txt"
cp Sources/Desktop/Resources/Licenses/*.txt "${RESOURCES_DIR}/Licenses/"

# Create PkgInfo
echo -n "APPL????" >"${CONTENTS_DIR}/PkgInfo"

echo "Signing app bundle with '${SIGN_IDENTITY}'..."
codesign --force --sign "$SIGN_IDENTITY" \
  --identifier "org.libred.kbdcmd" \
  --entitlements Sources/Desktop/Resources/Kbdcmd.entitlements \
  --options runtime \
  --timestamp=none \
  "${BUNDLE_DIR}"

codesign --verify --strict "${BUNDLE_DIR}"

echo "App bundle created at: ${BUNDLE_DIR}"
