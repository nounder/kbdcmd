#!/bin/sh
set -eu
umask 077

SCRIPT_DIR=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
SERVICE_FILE=org.libred.kbdcmd.plist
LABEL=org.libred.kbdcmd
DST_DIR=$HOME/Library/LaunchAgents
DST=$DST_DIR/$SERVICE_FILE
LOG_DIR=$HOME/Library/Logs/Kbdcmd
STDOUT_LOG=$LOG_DIR/stdout.log
STDERR_LOG=$LOG_DIR/stderr.log
DOMAIN=gui/$(id -u)
CLI=$HOME/bin/kbdcmd

if [ ! -f "$CLI" ] || [ ! -x "$CLI" ]; then
  echo "Error: $CLI is missing or not executable. Run 'make build-cli' first." >&2
  exit 1
fi

mkdir -p "$DST_DIR" "$LOG_DIR"
chmod 700 "$LOG_DIR"
touch "$STDOUT_LOG" "$STDERR_LOG"
chmod 600 "$STDOUT_LOG" "$STDERR_LOG"

STAGED_PLIST=$(mktemp "$DST_DIR/.$SERVICE_FILE.XXXXXX")
trap 'rm -f "$STAGED_PLIST"' EXIT
cat "$SCRIPT_DIR/$SERVICE_FILE" > "$STAGED_PLIST"
plutil -insert StandardOutPath -string "$STDOUT_LOG" "$STAGED_PLIST"
plutil -insert StandardErrorPath -string "$STDERR_LOG" "$STAGED_PLIST"
chmod 644 "$STAGED_PLIST"
mv -f "$STAGED_PLIST" "$DST"

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true

launchctl bootstrap "$DOMAIN" "$DST"
launchctl kickstart "$DOMAIN/$LABEL"

echo "Registered $LABEL with launchd and requested startup"
echo "Logs are in $LOG_DIR"
