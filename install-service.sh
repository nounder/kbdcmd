#!/bin/sh
set -eu
umask 077

SERVICE_FILE=org.libred.kbdcmd.plist
LABEL=org.libred.kbdcmd
DST_DIR=$HOME/Library/LaunchAgents
DST=$DST_DIR/$SERVICE_FILE
LOG_DIR=$HOME/Library/Logs/Kbdcmd
STDOUT_LOG=$LOG_DIR/stdout.log
STDERR_LOG=$LOG_DIR/stderr.log
DOMAIN=gui/$(id -u)

mkdir -p "$DST_DIR" "$LOG_DIR"
chmod 700 "$LOG_DIR"
touch "$STDOUT_LOG" "$STDERR_LOG"
chmod 600 "$STDOUT_LOG" "$STDERR_LOG"

STAGED_PLIST=$(mktemp "$DST_DIR/.$SERVICE_FILE.XXXXXX")
trap 'rm -f "$STAGED_PLIST"' EXIT
cat "$SERVICE_FILE" > "$STAGED_PLIST"
plutil -insert StandardOutPath -string "$STDOUT_LOG" "$STAGED_PLIST"
plutil -insert StandardErrorPath -string "$STDERR_LOG" "$STAGED_PLIST"
chmod 644 "$STAGED_PLIST"
mv -f "$STAGED_PLIST" "$DST"

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true

launchctl bootstrap "$DOMAIN" "$DST"
launchctl kickstart "$DOMAIN/$LABEL"

echo "Installed and started $LABEL"
echo "Logs are in $LOG_DIR"
