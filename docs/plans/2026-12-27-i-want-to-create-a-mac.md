# Skybert: Mac remote desktop for iPhone/iPad over wired

## Context

Goal: reach a Mac's screen from an iPhone or iPad without Tailscale. The network is wired (`~/repos/wired`, iroh-based, QUIC streams, NAT punching, relay fallback), joined through the existing VPS anchor. Because wired is embedded in the app, iOS needs no VPN profile or NetworkExtension.

Decisions made:
- Custom host: ScreenCaptureKit capture, hardware HEVC encode, CGEvent input. No VNC.
- Must work at the login screen, not only in a logged-in session.
- Both sides join the existing VPS anchor with an invite.

What is known about wired (checked in the repo):
- Swift binding (`bindings/swift`, UniFFI) supports iOS 16+ and macOS 13+; `scripts/xcframework.sh` builds `WiredFFI.xcframework` (macOS only), used with `WIRED_XCFRAMEWORK=1`.
- API: `join(options: JoinOptions(name:invite:stateDir:))`, `node.listen(service:allow:)`, `node.dial(target:)`, `WiredStream.read(max:)/write(data:)/finish()`, `node.path(node:)` (direct or relayed).
- Streams only, no datagrams. Each `dial` gives one reliable ordered stream.

Hard limits to accept:
- With FileVault on, the pre-boot unlock screen after a cold reboot has no network. No software can reach it. The login screen after logout or a restart with authenticated restart (`fdesetup authrestart`) is reachable.
- iOS suspends the app in the background; the session reconnects on foreground.
- Builds need a Mac. Only the pure-Swift protocol package can be tested on this Linux machine.

## Layout (repo `~/repos/skybert`, currently empty)

XcodeGen `project.yml`, following `~/repos/sessh-swift/project.yml` (xcconfig for team and bundle prefix, Swift 6).

| Target | Platform | Role |
|---|---|---|
| `SkybertKit` (Swift package) | all, incl. Linux | Wire protocol: message framing, input events, config. No Apple frameworks. |
| `SkybertMedia` (Swift package) | macOS, iOS | VideoToolbox encoder and decoder wrappers. |
| `skybertd` | macOS | Root LaunchDaemon. Owns the wired node and routes clients to the active session's agent. |
| `skybert-agent` | macOS | LaunchAgent in the login window and user sessions. Captures, encodes, injects input. |
| `SkybertHost` | macOS | Menu bar app: invite entry, permission prompts, allowed devices, install/uninstall of the daemon and agent. |
| `Skybert` | iOS/iPadOS | Client app. |

`scripts/build-wired.sh` runs wired's `xcframework.sh` and points the Wired package at the result (same idea as sessh-swift's `scripts/build-native.sh`).

## Protocol

Two wired services on the Mac, both with `allow:` set to the approved device names:
- `control@<mac>`: one stream, length-prefixed messages both ways. Client sends hello (version, screen size, scale), pointer, scroll, key, text, clipboard, quality requests. Host sends display list, cursor shape and position, clipboard, session state (login window or user).
- `video@<mac>`: one stream, host to client. Each message: header (display id, timestamp, keyframe flag, length) plus one HEVC access unit. Parameter sets are sent with every keyframe.

Handling the lack of datagrams: the host never queues frames. While the previous frame's `write` is still awaiting, captured frames are skipped; if the backlog lasts, bitrate drops and the next sent frame is a keyframe. The client reports decode-to-display delay on the control stream for the same loop.

## Mac host

- **Capture**: `SCStream` per display, BGRA/NV12, up to 60 fps, cursor excluded (sent separately for a latency-free pointer).
- **Encode**: `VTCompressionSession`, HEVC, real-time, no B-frames, bitrate set from the feedback loop. H.264 fallback.
- **Input**: `CGEvent` posting for pointer, scroll and keys; Unicode text via `keyboardSetUnicodeString`.
- **Process split for the login screen**:
  - `skybertd` (root, `/Library/LaunchDaemons`) joins wired with state in `/Library/Application Support/Skybert`, so the node identity survives logouts and exists before login. It listens on a Unix socket.
  - `skybert-agent` (`/Library/LaunchAgents`, `LimitLoadToSessionType` = `LoginWindow` and `Aqua`) runs in each GUI session, connects to the daemon's socket, and does capture, encode and injection there.
  - The daemon forwards wired streams to the agent of the session that owns the console, and switches when login or logout happens, telling the client to expect a keyframe.
- **Permissions**: Screen Recording and Accessibility for the agent binary, granted once through `SkybertHost`.

## iOS client

- First run: paste or scan the invite, name the device; `join` with `stateDir` in Application Support. Later runs reuse the state.
- Mac picker from `node.members()`; shows direct or relayed from `node.path(node:)`.
- Video: parse access units into `CMSampleBuffer`s and enqueue on `AVSampleBufferDisplayLayer`.
- Input: trackpad-style touch (drag moves pointer, tap clicks, two-finger scroll and right-click), pinch to zoom the view, hardware keyboard and mouse through `GCKeyboard`/`GCMouse`, on-screen keyboard with a modifier bar.
- Reconnect when the app returns to the foreground or the path changes.

## Phases

0. **Spike, before anything else (riskiest parts)**
   - Build the xcframework; run a Swift echo between the Mac and an iPad through the VPS anchor, including on cellular.
   - Prove an agent with `LimitLoadToSessionType = LoginWindow` can capture the login window and post key events there, and find out how Screen Recording consent applies to it. If ScreenCaptureKit is refused there, try `CGDisplayStream`; if both are, the login screen falls back to exposing built-in Screen Sharing over wired for that state only.
1. **Logged-in session, end to end**: SkybertKit protocol, single-process host, video plus pointer and keyboard, iOS client. Usable on LAN.
2. **Quality**: skip-and-adapt bitrate loop, cursor channel, Retina scaling, multiple displays, clipboard.
3. **Login screen**: split into `skybertd` and `skybert-agent`, session switching, installer in `SkybertHost`.
4. **Shipping**: notarized Mac build with an installer package, TestFlight for iOS.

## Verification

- `swift test` for `SkybertKit` (framing round-trips, partial reads, oversized messages); runs on Linux.
- Phase 0 echo test shows `path(node:)` as direct on LAN and reports the result on cellular.
- On-screen stats overlay in the client: fps, bitrate, capture-to-display delay, direct or relayed. Targets: under 100 ms on LAN, usable through the relay.
- Throttle the link with Network Link Conditioner and confirm delay recovers instead of growing.
- Log out on the Mac, connect, type the password, land in the session without reconnecting manually. Repeat after a restart.
- Connect from a device not in `allow:` and confirm it is refused; `wired revoke` a device and confirm its session drops.

## Later, in wired itself (not part of this plan)

A datagram API in wired would let lost video packets be dropped instead of retransmitted. Only worth doing if phase 2 shows the stream approach is not good enough on poor links.
