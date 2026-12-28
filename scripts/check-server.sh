#!/usr/bin/env bash
# Runs the script that sets up a server, for real but in a sandbox: it downloads the wired release,
# creates a network and prints the invite. Only systemd and the user accounts are played by stubs.
# Runs it three times: fresh, unchanged, and with an older wired installed.
set -euo pipefail
cd "$(dirname "$0")/.."
BOX="$(mktemp -d)"
trap 'rm -rf "$BOX"' EXIT
mkdir -p "$BOX"/{stubs,bin,etc,units,var}
SKYBERT_SERVER_SCRIPT="$BOX/setup.sh" swift test --package-path SkybertKit --scratch-path .build/server --filter writesTheScript >/dev/null

stub() { cat >"$BOX/stubs/$1"; chmod +x "$BOX/stubs/$1"; }
stub runuser <<'END'
#!/bin/sh
shift 3
exec "$@"
END
stub id <<'END'
#!/bin/sh
exit 0
END
stub install <<'END'
#!/bin/sh
# There is one user in here, so ownership can't be set.
for a; do shift; case "$a" in -o|-g) skip=1 ;; *) if [ -n "${skip:-}" ]; then skip=; else set -- "$@" "$a"; fi ;; esac; done
exec /usr/bin/install "$@"
END
stub systemctl <<'END'
#!/bin/sh
echo "$1" >>/box/systemctl.log
case "$1" in start|restart)
  WIRED_STATE_DIR=/var/lib/wired /usr/local/bin/wired run --config /etc/wired/wired.toml >/box/wired.log 2>&1 &
  # The invite can only come from the running service.
  sleep 1 ;;
esac
END

run() {
  : >"$BOX/systemctl.log"
  bwrap --unshare-user --unshare-pid --uid 0 --gid 0 --die-with-parent \
    --tmpfs / --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib /lib64 \
    --dir /etc/systemd/system \
    --ro-bind /etc/ssl /etc/ssl --ro-bind-try /etc/ca-certificates /etc/ca-certificates \
    --ro-bind /etc/resolv.conf /etc/resolv.conf --ro-bind-try /etc/nsswitch.conf /etc/nsswitch.conf \
    --bind "$BOX/bin" /usr/local/bin --bind "$BOX/etc" /etc/wired --bind "$BOX/units" /etc/systemd/system \
    --bind "$BOX/var" /var/lib/wired --bind "$BOX" /box --tmpfs /tmp --dev /dev --proc /proc \
    --setenv PATH /box/stubs:/usr/local/bin:/usr/bin /bin/sh /box/setup.sh
}
invite() { sed -n 's/^skybert-invite: \(wired1.*\)/\1/p' "$1"; }
expect() { if [[ "$2" != "$3" ]]; then echo "error: $1: expected '$3', got '$2'"; exit 1; fi; echo "ok: $1"; }

run >"$BOX/first"
[[ -n "$(invite "$BOX/first")" ]] || { echo "error: no invite"; exit 1; }
expect "a new server starts wired" "$(tail -1 "$BOX/systemctl.log")" restart
run >"$BOX/second"
expect "a second run keeps the network" "$(invite "$BOX/second" | sha256sum)" "$(invite "$BOX/first" | sha256sum)"
expect "and doesn't restart wired" "$(tail -1 "$BOX/systemctl.log")" start
rm -f "$BOX/bin/wired"
printf '#!/bin/sh\necho wired 0.2.0\n' >"$BOX/bin/wired"
run >"$BOX/third"
expect "an older wired is replaced" "$("$BOX/bin/wired" --version)" "wired $(sed -n 's/^want=//p' "$BOX/setup.sh")"
expect "and restarted, with its network" "$(tail -1 "$BOX/systemctl.log") $(invite "$BOX/third" | sha256sum)" "restart $(invite "$BOX/first" | sha256sum)"
