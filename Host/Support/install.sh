#!/bin/bash
# Installs or updates the daemon and agent. Runs as root, from Skybert.app or the installer package.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
RESOURCES="$(cd "$(dirname "$0")" && pwd)"
TOOLS="$RESOURCES/../MacOS"
SUPPORT="/Library/Application Support/Skybert"
DAEMON=/Library/LaunchDaemons/dev.skybert.daemon.plist
AGENT=/Library/LaunchAgents/dev.skybert.agent.plist

# Whoever is at the screen; their agent restarts now, others' at their next login.
CONSOLE_UID="$(stat -f %u /dev/console)"

# Refuse binaries that were changed after signing.
for tool in skybertd skybert-agent; do codesign --verify --strict "$TOOLS/$tool"; done

launchctl bootout system "$DAEMON" 2>/dev/null || true
[[ "$CONSOLE_UID" == 0 ]] || launchctl bootout "gui/$CONSOLE_UID" "$AGENT" 2>/dev/null || true

# Root runs these, so only root may be able to change them: copies, not links into the app.
install -d -o root -g wheel -m 755 "$SUPPORT" "$SUPPORT/bin" /Library/Logs/Skybert
install -d -o root -g wheel -m 700 "$SUPPORT/state"
for tool in skybertd skybert-agent; do
  # A new file each time: macOS kills a running program whose signed file changes under it.
  install -o root -g wheel -m 755 "$TOOLS/$tool" "$SUPPORT/bin/.$tool.new"
  mv -f "$SUPPORT/bin/.$tool.new" "$SUPPORT/bin/$tool"
done
install -o root -g wheel -m 644 "$RESOURCES/dev.skybert.daemon.plist" "$DAEMON"
install -o root -g wheel -m 644 "$RESOURCES/dev.skybert.agent.plist" "$AGENT"

# bootout returns before the old job is gone, so the first tries may fail.
bootstrap() {
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    launchctl bootstrap "$1" "$2" 2>/dev/null && return
    sleep 0.5
  done
  launchctl bootstrap "$1" "$2"
}
bootstrap system "$DAEMON"
[[ "$CONSOLE_UID" == 0 ]] || bootstrap "gui/$CONSOLE_UID" "$AGENT"
