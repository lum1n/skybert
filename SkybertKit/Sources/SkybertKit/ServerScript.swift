import Foundation

/// Turns a Linux machine into the network's wired anchor. Nothing in here depends on who hosts it:
/// it needs systemd, curl and root, and an HTTPS proxy in front of `relayPort`.
public enum ServerScript {
    /// Must speak the same wired protocol as the binding the apps are built with;
    /// scripts/build-wired.sh refuses another version.
    public static let wiredVersion = "0.3.0"
    static let checksums = [
        "x64": "870e1f10219d39b2db274da400a1525bea834d8b4927d7978858207a65328a6d",
        "arm64": "4a56043ee3193106aeb057b540f01c011479a17eb25318a8ce05a396b46e4709",
    ]
    public static let relayPort = 8790

    /// Printed first, so a failure of the script can be told from a machine that isn't up yet.
    static let started = "skybert: started"
    static let invitePrefix = "skybert-invite: "

    /// Safe to run again: it keeps an existing network, and never replaces a newer wired.
    public static func text(name: String, relayURL: String) -> String {
        precondition(NodeName.isValid(name) && URL(string: relayURL) != nil && !relayURL.contains(where: { "\"'\\\n$`".contains($0) }))
        return """
        set -eu
        echo "\(started)"
        fail() { echo "$*" >&2; exit 1; }
        command -v systemctl >/dev/null || fail "This server has no systemd."
        case "$(uname -m)" in
          x86_64) arch=x64 sum=\(checksums["x64"]!) ;;
          aarch64) arch=arm64 sum=\(checksums["arm64"]!) ;;
          *) fail "wired has no build for $(uname -m)." ;;
        esac
        want=\(wiredVersion)
        bin=/usr/local/bin/wired
        changed=
        have=$("$bin" --version 2>/dev/null | cut -d' ' -f2) || true
        if [ "$(printf '%s\\n' "$want" "${have:-0}" | sort -V | tail -n 1)" != "${have:-0}" ]; then
          tmp=$(mktemp -d)
          file="wired-$want-linux-$arch.tar.gz"
          curl -fsSL --retry 3 -o "$tmp/$file" "https://github.com/lum1n/wired/releases/download/v$want/$file" || fail "Couldn't download wired."
          echo "$sum  $tmp/$file" | sha256sum -c --quiet - || fail "The wired download is damaged."
          tar -xzf "$tmp/$file" --no-same-owner -C "$tmp" wired
          install -m 755 "$tmp/wired" "$bin"
          rm -r "$tmp"
          changed=1
        fi
        id wired >/dev/null 2>&1 || useradd --system --home-dir /var/lib/wired --shell /usr/sbin/nologin wired
        install -d -m 700 -o wired -g wired /var/lib/wired
        install -d -m 755 /etc/wired
        put() {
          cat >"$1.new"
          if cmp -s "$1.new" "$1"; then rm "$1.new"; else mv "$1.new" "$1"; changed=1; fi
        }
        put /etc/wired/wired.toml <<'END'
        name = "\(name)"
        role = "anchor"

        [relay]
        url = "\(relayURL)"
        bind = "0.0.0.0:\(relayPort)"
        END
        put /etc/systemd/system/wired.service <<'END'
        [Unit]
        Description=Wired node, set up by Skybert
        Wants=network-online.target
        After=network-online.target

        [Service]
        User=wired
        Group=wired
        StateDirectory=wired
        StateDirectoryMode=0700
        Environment=WIRED_STATE_DIR=/var/lib/wired
        ExecStart=/usr/local/bin/wired run --config /etc/wired/wired.toml
        Restart=always
        RestartSec=5
        NoNewPrivileges=yes
        ProtectSystem=strict
        ProtectHome=yes
        PrivateTmp=yes
        PrivateDevices=yes
        CapabilityBoundingSet=

        [Install]
        WantedBy=multi-user.target
        END
        as_wired() { runuser -u wired -- env WIRED_STATE_DIR=/var/lib/wired "$@"; }
        # Prints the invite once the node answers.
        invite() {
          n=0
          until as_wired "$bin" invite 2>/dev/null; do
            n=$((n + 1))
            [ "$n" -lt 60 ] || return 1
            sleep 0.5
          done
        }
        if [ ! -e /var/lib/wired/anchor/state ]; then
          # wired creates a network only when told to, so the service never does it by accident.
          as_wired "$bin" run --config /etc/wired/wired.toml --new >/dev/null 2>&1 &
          pid=$!
          invite >/dev/null || { kill "$pid" 2>/dev/null; fail "wired couldn't create the network."; }
          kill "$pid"
          wait "$pid" || true
        fi
        systemctl daemon-reload
        systemctl enable --quiet wired
        if [ -n "$changed" ]; then systemctl restart wired; else systemctl start wired; fi
        text=$(invite) || fail "wired didn't start. See: journalctl -u wired"
        echo "\(invitePrefix)$text"

        """
    }

    static func invite(in output: String) -> String? {
        output.split(whereSeparator: \.isNewline)
            .last { $0.hasPrefix(invitePrefix) }
            .map { $0.dropFirst(invitePrefix.count).trimmingCharacters(in: .whitespaces) }
            .flatMap { $0.hasPrefix("wired1") ? $0 : nil }
    }
}
