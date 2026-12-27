# Skybert

See and control a Mac from an iPhone or iPad, over your own [wired](https://github.com/lum1n/wired) network. No VPN profile, and it is built to work at the login window too.

## Status

Everything compiles and links for macOS and iOS, and the protocol, pacing, routing and access control are tested over a real wired network on Linux. **Capture, input, video decoding and the login window have not run on Apple hardware yet.** Start with the login window probe below.

## Build

On a Mac with Xcode, Rust and XcodeGen, and wired checked out next to this repository (or `WIRED_SRC` set):

```sh
scripts/build-wired.sh     # Wired/WiredFFI.xcframework
scripts/bootstrap-mac.sh   # Skybert.xcodeproj
```

Put your team in `Config/Local.xcconfig` (see `Config/Skybert.xcconfig`). Schemes: `Skybert` (iOS) and `SkybertHost` (macOS, with the daemon and agent inside).

`swift test --package-path SkybertMedia` checks encoding and decoding on a Mac.

On Linux, `scripts/build-wired.sh` and `scripts/check.sh` compile every target against xtool's Darwin SDK and run the tests that don't need a Mac. Set `SWIFT_SDKS_PATH` if the SDK isn't in `~/.config/swiftpm/swift-sdks`.

## Set up

1. Mac: open SkybertHost, install the service, and join with an invite from the anchor. Allow Screen Recording and Accessibility.
2. iPhone or iPad: scan the code from "Show Invite Code…" on the Mac, or paste the invite.
3. Mac: turn the device on under Devices. Until then it can't connect.

## Does the login window work on this macOS?

```sh
sudo scripts/probe-login-window.sh start /path/to/skybert-agent
# allow it in System Settings, log out, wait ten seconds, log in
sudo scripts/probe-login-window.sh finish
```

The report says whether the screenshot had content and whether the pointer moved.

To try a logged-in session without installing anything:

```sh
WIRED_INVITE=wired1… skybert-agent standalone my-mac my-ipad
```

## How it fits together

| Path | What |
|---|---|
| `SkybertKit` | Protocol, frame pacing, session routing, client and host sessions. No Apple frameworks. |
| `SkybertMedia` | VideoToolbox encoder, sample buffers for the display layer. |
| `WiredBridge`, `Wired` | wired streams as SkybertKit streams; the built wired library. |
| `Host/skybertd`, `Host/Daemon` | Root daemon. Owns the wired node, so the Mac stays reachable across login and logout. |
| `Host/skybert-agent`, `Host/Agent` | One per login session, and one in the login window. Captures, encodes, posts input. |
| `Host/SkybertHost`, `Host/Support` | Menu bar app and the installer it runs. |
| `Skybert` | The iOS app. |

A client opens two wired streams, `control@<mac>` and `video@<mac>`. The daemon passes whole frames to the agent whose session is on screen, and when that changes it replays the client's hello to the next agent, which starts with a keyframe.

wired has no datagrams, and a finished write only means QUIC has buffered the data. So the client acknowledges each frame, and the host skips pictures *before* encoding them while acknowledgements lag (`FramePacer`).

## Limits

- With FileVault on, nothing can reach the unlock screen after a cold boot. `sudo fdesetup authrestart` restarts past it.
- iOS suspends the app in the background; it reconnects when you return.
- Leaving a network on a device doesn't remove it from the network. Use `wired revoke <name>` on the anchor.
