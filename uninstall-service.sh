#!/bin/sh
set -eu

LABEL=org.libred.kbdcmd
AGENT_DIR=$HOME/Library/LaunchAgents
PLIST=$AGENT_DIR/$LABEL.plist
DOMAIN=gui/$(id -u)
TARGET=$DOMAIN/$LABEL

has_plist=false
if [ -e "$PLIST" ] || [ -L "$PLIST" ]; then
  has_plist=true
fi

plist_value() {
  /usr/bin/plutil -extract "$1" raw -expect "$2" -o - "$PLIST" 2>/dev/null
}

unrecognized_agent() {
  printf 'Could not recognize the Kbdcmd CLI launch agent at %s.\n' "$PLIST" >&2
  exit 1
}

if "$has_plist"; then
  if [ -L "$PLIST" ] || [ ! -f "$PLIST" ] ||
    [ "$(plist_value Label string)" != "$LABEL" ] ||
    /usr/bin/plutil -type Program "$PLIST" >/dev/null 2>&1 ||
    [ "$(plist_value ProgramArguments array)" != 3 ] ||
    [ "$(plist_value ProgramArguments.0 string)" != /bin/sh ] ||
    [ "$(plist_value ProgramArguments.1 string)" != -c ]; then
    unrecognized_agent
  fi

  command=$(plist_value ProgramArguments.2 string) || unrecognized_agent
  case "$command" in
    'exec "$HOME/bin/kbdcmd" daemon' | 'echo $HOME $PATH; exec $HOME/bin/kbdcmd daemon') ;;
    *) unrecognized_agent ;;
  esac
fi

if service=$(/bin/launchctl print "$TARGET" 2>&1); then
  # bootout matches by label. Check the source plist before stopping the job.
  loaded_path=$(printf '%s\n' "$service" | awk '/^[[:space:]]*path = / { sub(/^[[:space:]]*path = /, ""); print; exit }')
  physical_dir=$(cd -P "$AGENT_DIR" 2>/dev/null && pwd) || physical_dir=$AGENT_DIR
  if [ "$loaded_path" != "$PLIST" ] && [ "$loaded_path" != "$physical_dir/$LABEL.plist" ]; then
    printf 'A different service is using the %s label.\n' "$LABEL" >&2
    exit 1
  fi
  if ! "$has_plist"; then
    # Without the plist, verify the loaded job's arguments before using its label.
    loaded_program=$(printf '%s\n' "$service" | awk '/^[[:space:]]*program = / { sub(/^[[:space:]]*program = /, ""); print; exit }')
    [ "$loaded_program" = /bin/sh ] || unrecognized_agent
    loaded_arguments=$(printf '%s\n' "$service" | awk '
      /^[[:space:]]*arguments = [{][[:space:]]*$/ { in_arguments = 1; next }
      in_arguments && /^[[:space:]]*[}][[:space:]]*$/ { exit }
      in_arguments { sub(/^[[:space:]]+/, ""); print }
    ')
    case "$loaded_arguments" in
      '/bin/sh
-c
exec "$HOME/bin/kbdcmd" daemon' | '/bin/sh
-c
echo $HOME $PATH; exec $HOME/bin/kbdcmd daemon') ;;
      *) unrecognized_agent ;;
    esac
  fi
  /bin/launchctl bootout "$TARGET"
else
  status=$?
  # launchctl print returns 113 when the named service is absent.
  if [ "$status" -ne 113 ]; then
    printf 'Could not check the Kbdcmd CLI launch agent (launchctl %s).\n%s\n' "$status" "$service" >&2
    exit 1
  fi
  if ! "$has_plist"; then
    echo "The Kbdcmd CLI launch agent is already uninstalled."
    exit 0
  fi
fi

if "$has_plist"; then
  rm "$PLIST"
fi
echo "Uninstalled the Kbdcmd CLI launch agent."
