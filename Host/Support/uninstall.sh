#!/bin/bash
# Removes the daemon and agent. Keeps the network identity and settings, in
# /Library/Application Support/Skybert/state, so installing again carries on.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
CONSOLE_UID="$(stat -f %u /dev/console)"
launchctl bootout system /Library/LaunchDaemons/dev.skybert.daemon.plist 2>/dev/null || true
[[ "$CONSOLE_UID" == 0 ]] ||
  launchctl bootout "gui/$CONSOLE_UID" /Library/LaunchAgents/dev.skybert.agent.plist 2>/dev/null || true
rm -f /Library/LaunchDaemons/dev.skybert.daemon.plist /Library/LaunchAgents/dev.skybert.agent.plist
rm -f /var/run/skybert.sock
rm -f "/Library/Application Support/Skybert/bin/skybertd" "/Library/Application Support/Skybert/bin/skybert-agent"
