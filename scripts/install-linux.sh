#!/usr/bin/env bash
# Builds Skybert for this Linux computer and installs it for this user: ~/.local/bin/skybert and a
# systemd user service. Run it again to update, also after a system update that brings a new FFmpeg.
#
#   scripts/install-linux.sh             build, install and start
#   scripts/install-linux.sh uninstall   remove both; the network identity and settings stay
#
# Needs Swift, Rust, and the headers of wayland, libxkbcommon, FFmpeg, curl and systemd.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $EUID -ne 0 ]] || { echo "run this as the user whose desktop it is, not as root" >&2; exit 1; }
BIN="$HOME/.local/bin/skybert"
UNITS="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

if [[ "${1:-}" == uninstall ]]; then
  systemctl --user disable --now skybert.service 2>/dev/null || true
  rm -f "$BIN" "$UNITS/skybert.service"
  systemctl --user daemon-reload
  echo "Removed. Its settings are still in ${XDG_STATE_HOME:-$HOME/.local/state}/skybert."
  exit 0
fi

for library in libcurl wayland-client xkbcommon libavcodec libavutil libswscale libsystemd; do
  pkg-config --exists "$library" || { echo "the development files of $library are missing" >&2; exit 1; }
done
[[ -f Wired/lib/libwired_swift.a ]] || WIRED_PLATFORMS=host scripts/build-wired.sh
# With Swift's libraries inside, so that it survives an update of the toolchain. Only SwiftPM's
# older build system finds all of them.
SKYBERT_WIRED_HOST=1 swift build --build-system native -c release --static-swift-stdlib \
  --scratch-path .build/host-release --product skybert
BUILT=.build/host-release/release/skybert
"$BUILT" check || echo "This desktop can't be shared right now; installing anyway." >&2

mkdir -p "$(dirname "$BIN")" "$UNITS"
# A new file, so the running service keeps the one it has until it restarts.
install -m 755 "$BUILT" "$BIN.new"
mv -f "$BIN.new" "$BIN"
install -m 644 Host/Linux/Support/skybert.service "$UNITS/skybert.service"
systemctl --user daemon-reload
systemctl --user enable skybert.service
systemctl --user restart skybert.service
echo "Installed. Next: skybert setup"
