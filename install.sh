#!/bin/bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
APP_PATH="/Applications/Kbdcmd.app"
RUNNING_APP='^/Applications/Kbdcmd\.app/Contents/MacOS/Kbdcmd$'

# Replacing a signed executable while it is running invalidates its mapped
# code pages. Ask the app to quit so it can restore audio and release the mic.
if pgrep -f "$RUNNING_APP" >/dev/null; then
  osascript -e 'tell application id "org.libred.kbdcmd" to quit'
  for _ in {1..50}; do
    if ! pgrep -f "$RUNNING_APP" >/dev/null; then
      break
    fi
    sleep 0.1
  done
  if pgrep -f "$RUNNING_APP" >/dev/null; then
    echo "Kbdcmd is still running; quit it before installing." >&2
    exit 1
  fi
fi

# Stage the complete bundle before replacing the installed copy.
STAGING_DIR=$(mktemp -d /Applications/.kbdcmd-install.XXXXXX)
trap 'rm -rf "$STAGING_DIR"' EXIT
ditto "$SCRIPT_DIR/.build/Kbdcmd.app" "$STAGING_DIR/Kbdcmd.app"
rm -rf "$APP_PATH"
mv "$STAGING_DIR/Kbdcmd.app" "$APP_PATH"
