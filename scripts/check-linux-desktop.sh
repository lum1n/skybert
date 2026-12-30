#!/usr/bin/env bash
# Tests the Linux host on a real compositor that nobody is looking at: Sway without a display. Each
# codec gets a desktop of its own, and so does reading windows as text, all at the same time. Needs
# sway, kitty, wl-clipboard, ffmpeg, firefox, zenity and at-spi2-core, and scripts/build-wired.sh to have run.
#
#   SWAY                    the sway to run (default: sway)
#   SKYBERT_ENCODER         test this encoder, such as hevc_vaapi, instead of the first that works
#   SKYBERT_TEST_CHROMIUM   read web pages in this Chromium-based browser instead of Firefox
#   SKYBERT_TEST_PICTURES   keep a picture from each codec, as the client saw it, in this directory
set -uo pipefail
cd "$(dirname "$0")/.."
SWAY="${SWAY:-sway}"
command -v "$SWAY" >/dev/null || { echo "sway isn't installed; set SWAY to one" >&2; exit 1; }
case "${SKYBERT_ENCODER:-}" in
  hevc*) CODECS=(hevc) ;;
  h264* | libx264) CODECS=(h264) ;;
  *) CODECS=(hevc h264 reader) ;;
esac
SKYBERT_WIRED_HOST=1 swift build --build-tests --scratch-path .build/host >/dev/null || {
  echo "FAILED  build; run: SKYBERT_WIRED_HOST=1 swift build --build-tests --scratch-path .build/host"
  exit 1
}

# Short, because socket paths may not be long.
WORK="$(mktemp -d /tmp/skydesk.XXXX)"
PIDS=()
cleanup() {
  for pid in $(cat "$WORK"/*/pids 2>/dev/null); do kill "$pid" 2>/dev/null; done
  rm -rf "$WORK"
}
trap cleanup EXIT

wait_for() { for _ in $(seq 50); do compgen -G "$1" >/dev/null && return; sleep 0.1; done; return 1; }

desktop() {
  local codec=$1 dir="$WORK/$1"
  mkdir -m 700 "$dir"
  # Nothing here may find the session this runs in.
  export XDG_RUNTIME_DIR="$dir"
  unset WAYLAND_DISPLAY DISPLAY DBUS_SESSION_BUS_ADDRESS SWAYSOCK
  # Scaled, for the arithmetic between points and pixels.
  cat >"$dir/sway.conf" <<CONF
output HEADLESS-1 mode 1920x1080 scale 1.5
default_border none
xwayland disable
CONF
  WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 "$SWAY" -c "$dir/sway.conf" >"$dir/sway.log" 2>&1 &
  echo $! >"$dir/pids"
  wait_for "$dir/wayland-*.lock" || { cat "$dir/sway.log"; return 1; }
  export WAYLAND_DISPLAY
  WAYLAND_DISPLAY="$(basename "$(ls "$dir"/wayland-*.lock)" .lock)"
  if [[ $codec == reader ]]; then
    # Their settings and profiles stay in here too. Their own bus, with accessibility on.
    HOME="$dir" XDG_CONFIG_HOME="$dir/config" SKYBERT_TEST_READER=1 timeout -k 5 60 dbus-run-session -- sh -c '
      busctl --user set-property org.a11y.Bus /org/a11y/bus org.a11y.Status IsEnabled b true &&
      .build/host/debug/SkybertLinuxTests-test-runner --testing-library swift-testing --filter ReaderTests'
    return
  fi
  SKYBERT_TEST_DESKTOP=1 SKYBERT_TEST_CODEC=$codec timeout -k 5 60 \
    .build/host/debug/SkybertLinuxTests-test-runner --testing-library swift-testing --filter DesktopTests
}

[[ -n "${SKYBERT_TEST_PICTURES:-}" ]] && mkdir -p "$SKYBERT_TEST_PICTURES" && SKYBERT_TEST_PICTURES="$(realpath "$SKYBERT_TEST_PICTURES")"
mkdir -p .build/check
for codec in "${CODECS[@]}"; do
  desktop "$codec" >".build/check/desktop-$codec.log" 2>&1 &
  PIDS+=($!)
done
FAILED=0
for i in "${!PIDS[@]}"; do
  log=".build/check/desktop-${CODECS[$i]}.log"
  if wait "${PIDS[$i]}" && grep -qE 'Test run with [12] tests? .*passed' "$log"; then
    echo "ok      ${CODECS[$i]}  $(grep -oE '[0-9]+ fps.*|browser: read in .*' "$log")"
  else
    FAILED=1
    echo "FAILED  ${CODECS[$i]}  (see $log)"
    grep -E '✘|rror' "$log" | cut -c1-300 | head -10
  fi
done
exit $FAILED
