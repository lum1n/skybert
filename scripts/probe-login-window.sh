#!/bin/bash
# Phase 0: finds out whether an agent in the login window may capture it and post input.
#
#   sudo scripts/probe-login-window.sh start /path/to/skybert-agent
#   ... log out, wait ten seconds at the login window, log in ...
#   sudo scripts/probe-login-window.sh finish
#
# After `start`, before logging out, allow /Library/SkybertProbe/skybert-agent under Screen
# Recording and Accessibility in System Settings, so a refusal isn't just a missing permission.
set -euo pipefail
[[ "$(uname)" == Darwin && $EUID -eq 0 ]] || { echo "run with sudo on the Mac" >&2; exit 1; }
PLIST=/Library/LaunchAgents/dev.skybert.probe.plist
case "${1:-}" in
  start)
    install -d -o root -g wheel -m 755 /Library/SkybertProbe
    install -o root -g wheel -m 755 "${2:?path to skybert-agent}" /Library/SkybertProbe/skybert-agent
    rm -f /Library/SkybertProbe/report.txt /Library/SkybertProbe/errors.txt
    cat >"$PLIST" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>dev.skybert.probe</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Library/SkybertProbe/skybert-agent</string>
    <string>probe</string>
    <string>/Library/SkybertProbe/report.txt</string>
  </array>
  <key>LimitLoadToSessionType</key><string>LoginWindow</string>
  <key>RunAtLoad</key><true/>
  <key>StandardErrorPath</key><string>/Library/SkybertProbe/errors.txt</string>
</dict>
</plist>
PLIST
    chmod 644 "$PLIST"
    echo "Allow /Library/SkybertProbe/skybert-agent under Screen Recording and Accessibility, log out,"
    echo "wait ten seconds, log in, and run: sudo $0 finish" ;;
  finish)
    cat /Library/SkybertProbe/report.txt 2>/dev/null ||
      echo "No report: the agent never ran in the login window, or it hung."
    if [[ -s /Library/SkybertProbe/errors.txt ]]; then echo "--- errors"; cat /Library/SkybertProbe/errors.txt; fi
    rm -f "$PLIST" /Library/SkybertProbe/skybert-agent /Library/SkybertProbe/report.txt /Library/SkybertProbe/errors.txt
    rmdir /Library/SkybertProbe ;;
  *) sed -n '2,9p' "$0"; exit 2 ;;
esac
