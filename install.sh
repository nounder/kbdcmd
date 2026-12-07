#!/bin/bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
APP_PATH="/Applications/Kbdcmd.app"
RUNNING_APP='^/Applications/Kbdcmd\.app/Contents/MacOS/Kbdcmd$'

# An update must satisfy the requirement macOS can have stored for the
# installed app. Refuse an ad hoc installation, whose requirement is a hash.
INSTALLED_REQUIREMENT=""
case "${1:-}" in
  --preserve-permissions)
    if ! INSTALLED_REQUIREMENT=$(
      /usr/bin/codesign -d -r- "$APP_PATH" 2>/dev/null |
        /usr/bin/sed -n -E 's/^(# )?designated => //p'
    ) || [[ -z "$INSTALLED_REQUIREMENT" || "$INSTALLED_REQUIREMENT" == cdhash\ * ]]; then
      echo "Install a certificate-signed build first with 'make signing-cert && KBDCMD_REQUIRE_CERT=1 make setup'." >&2
      exit 1
    fi
    ;;
  "") ;;
  *)
    echo "Usage: $0 [--preserve-permissions]" >&2
    exit 2
    ;;
esac

# Copy and validate the replacement before asking the running app to quit.
STAGING_DIR=$(mktemp -d /Applications/.kbdcmd-install.XXXXXX)
trap 'rm -rf "$STAGING_DIR"' EXIT
ditto "$SCRIPT_DIR/.build/Kbdcmd.app" "$STAGING_DIR/Kbdcmd.app"
if [[ -n "$INSTALLED_REQUIREMENT" ]] &&
  ! /usr/bin/codesign --verify --strict -R "=$INSTALLED_REQUIREMENT" "$STAGING_DIR/Kbdcmd.app"; then
  echo "The new build does not match the installed signing identity. Use the same certificate and retry." >&2
  exit 1
fi

# Replacing a signed executable while it is running invalidates its mapped
# code pages. Ask the app to quit so it can restore audio and release the mic.
if pgrep -f "$RUNNING_APP" >/dev/null; then
  /usr/bin/osascript -l JavaScript -e '
    ObjC.import("AppKit")
    function run(argv) {
      const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier("org.libred.kbdcmd")
      for (let i = 0; i < apps.count; i++) {
        const app = apps.objectAtIndex(i)
        const bundle = app.bundleURL
        if (!bundle.isNil() && ObjC.unwrap(bundle.path) === argv[0] && !app.terminate && !app.terminated) {
          throw new Error("Could not ask Kbdcmd to quit")
        }
      }
    }
  ' "$APP_PATH"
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

rm -rf "$APP_PATH"
mv "$STAGING_DIR/Kbdcmd.app" "$APP_PATH"
