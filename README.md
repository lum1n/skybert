# Skybert

See and control a Mac or a Linux desktop from an iPhone, an iPad or another Mac, over your own [wired](https://github.com/lum1n/wired) network. No VPN profile, and on a Mac it is built to work at the login window too.

## Status

Everything compiles and links for macOS and iOS, and the protocol, pacing, routing and access control are tested over a real wired network on Linux. **Neither app has run on Apple hardware yet: not capture, input, video decoding, the Mac viewer's window or the login window.** Start with the login window probe below.

The Linux host runs: capture, encoding, input and the clipboard are tested against real Sway and Hyprland desktops, with a test client in place of the iOS app. The MCP server is tested the same way, on Sway; on a Mac it is only compiled.

## Build

On a Mac with Xcode, Rust and XcodeGen:

```sh
scripts/build-wired.sh     # Wired/WiredFFI.xcframework
scripts/bootstrap-mac.sh   # Skybert.xcodeproj
```

`build-wired.sh` fetches and builds the wired release named in `Wired/VERSION`. To move to another one, change that file and build again; every node in the network, the anchor included, must speak the same wired protocol. `WIRED_SRC=../wired` builds a checkout instead.

Put your team in `Config/Local.xcconfig` (see `Config/Skybert.xcconfig`). Schemes: `Skybert` (iOS) and `SkybertHost` (macOS, builds `Skybert.app` with the daemon and agent inside).

`swift test --package-path SkybertMedia` checks encoding and decoding on a Mac.

`scripts/release-mac.sh` builds, signs and notarizes the Mac app as `build/Skybert.pkg`, which also installs the service. It needs `INSTALLER_IDENTITY` (a Developer ID Installer certificate) and `NOTARY_PROFILE` (saved with `xcrun notarytool store-credentials`).

On Linux, `scripts/build-wired.sh` and `scripts/check.sh` compile every target against xtool's Darwin SDK and run the tests that don't need a Mac. Set `SWIFT_SDKS_PATH` if the SDK isn't in `~/.config/swiftpm/swift-sdks`.

`scripts/check-linux-desktop.sh` tests the Linux host on a Sway without a display.

## Linux

Skybert shares a Wayland session whose compositor has `ext-image-copy-capture`, `ext-data-control`, `wlr-virtual-pointer` and `virtual-keyboard`: Hyprland (tested with 0.57) and Sway from 1.11 (tested with 1.12). **GNOME and KDE don't work**; they want remote control to go through a desktop portal, which isn't built.

It needs Swift, Rust, wayland, libxkbcommon, curl, systemd and FFmpeg, at-spi2-core for agents that read windows as text, and `qrencode` to show the invite as a code. On Arch, those packages have the headers too.

```sh
scripts/install-linux.sh   # ~/.local/bin/skybert and a systemd user service
skybert setup              # creates or finds your server at exe.dev, joins, and shows the code to scan
skybert allow my-ipad      # until then the device can't connect
```

`skybert setup` uses the same server as a Mac on that exe.dev account. For a network you already have, use `skybert join NAME`, which asks for the invite. `skybert status` lists the devices, `skybert check` tests capturing and encoding, and `skybert` alone lists every command.

Video is encoded with NVENC or VAAPI if the GPU can, and with x264 otherwise. Pictures pass through main memory on the way.

Everything runs as your user, so the session has to be running: there is no login screen, but a lock screen is part of the session. ⌘ is the Super key. While someone is connected, the computer doesn't sleep or go idle. After a system update that brings a new major FFmpeg, run the installer again.

## Set up a Mac

1. Open Skybert and press **Set Up Skybert**. It creates a small server on your [exe.dev](https://exe.dev) account (a paid plan is needed) and joins its network. If ssh on the Mac already reaches exe.dev, that is all; otherwise the browser opens for you to approve a key, which you copy and paste back. The key lasts a day, reaches only servers Skybert made, and isn't stored. If you have a network already, paste its invite under Options instead (`skybert invite` prints it on Linux). That is enough to view other computers.
1. To share this Mac too, press **Install…** under This Mac. The service keeps the Mac reachable without the app and at the login window. Allow Screen Recording and Accessibility.
1. iPhone or iPad: scan the code the Mac shows after the setup (later: "Show Invite Code…"), or paste the invite. Then turn the device on under Devices on the Mac. Until then it can't connect.

A second Mac on the same exe.dev account finds the first one's server and joins the same network. Leaving a network doesn't delete the server; do that at exe.dev. To use your own server instead, run a wired anchor there and paste what `wired invite` prints under Options.

Only an administrator of the Mac can share it. After updating Skybert, choose "Update…" to replace the installed service. "Uninstall…" keeps the settings, so installing again carries on, and the app stays in the network to view other computers.

## Use on a Mac

The Mac app both shares its Mac and shows other computers. Under Computers, or "Connect to" in the menu bar, choose one; each opens in its own window. The other computer has to allow this Mac first, like any device: under Devices on a Mac, or with `skybert allow my-mac` on Linux.

- The pointer is where your mouse is. Pinch to zoom; the picture then follows the pointer to its edges.
- While the window is in front, shortcuts go to the other computer, ⌘Q and ⌘W included. macOS keeps a few for itself, such as ⌘Tab. Close the window with its red button.
- Text you copy on this Mac during a session is sent when you go back to its window, unless a password manager marked it as secret. "Send Clipboard" in the toolbar sends older text.
- The toolbar menu also has the display, the quality and the statistics.

Viewing doesn't need the service. If it is installed, the app views through it, which only administrators of the Mac can do.

## Use on an iPhone or iPad

Touch works like a trackpad:

| Gesture | Does |
|---|---|
| Drag | Move the pointer |
| Tap, double-tap | Click, double-click |
| Tap, then touch again and move | Drag with the button held |
| Two-finger tap | Right-click |
| Two-finger drag | Scroll |
| Pinch | Zoom the picture |
| Three-finger drag | Move the zoomed picture |

A hardware keyboard and mouse work too. “Mac” below also means a Linux computer. The menu in the top right corner has:

- The on-screen keyboard, with a bar for modifiers, Escape, Tab and the arrow keys. A modifier stays down until the next key.
- "Send Clipboard", which copies this device's text to the Mac. Text copied on the Mac while you are connected arrives by itself, unless a password manager marked it as secret. The login window has no clipboard.
- The display to show, if the Mac has more than one.
- Quality: Retina, frame rate and a bandwidth limit.
- Statistics: frame rate, bandwidth, delay, and whether the connection is direct or relayed.

## Let an AI agent use your computers

`skybert mcp` is an [MCP](https://modelcontextprotocol.io) server that gives an agent, such as Claude Code or Codex, the screens of your other computers: bring your own computer use. It runs next to the agent and goes through the same private network as everything else, directly or through your relay, which only sees encrypted traffic. Nothing is reachable from the internet, so agents that run at a provider, such as claude.ai's, can't use it.

1. Set up Skybert on the computer the agent runs on, with the service installed. Its own desktop doesn't have to be shared.
1. On the computer to control, allow that one's agents: `skybert allow --agents my-laptop` on Linux, or under Agents on a Mac.
1. Add the server to the agent. For Claude Code on Linux and on a Mac:

```sh
claude mcp add skybert -- skybert mcp
claude mcp add skybert -- "/Library/Application Support/Skybert/bin/skybert-agent" mcp
```

An agent can work in two ways, and mix them:

- **With text:** `read_screen` gives a window as a list of numbered buttons, fields, links and texts, from what apps tell screen readers. `press_element` and `set_text` act on those. No pictures, so it takes fewer tokens and also suits models that can't see.
- **With pictures:** `screenshot` (which can zoom in), `click`, `move`, `drag` and `scroll`.

`type_text`, `press_key` and `list_computers` go with both.

Not every app can be read. On Linux, Firefox and most GTK and Qt apps can. Chromium-based browsers and Electron apps need to be started with `--force-renderer-accessibility`. Terminals and games mostly can't, and need screenshots. While any device's agents may read, Skybert keeps the session's accessibility setting on, which apps may only notice when they start; it turns it off again afterwards if it was off before.

- You choose what each device's agents may do: `see` (screenshots), `read` (windows as text), `click` (the pointer, and pressing elements) and `type` (keys, text and filling in fields). They get all of them unless you say otherwise, for example with `skybert allow --agents my-laptop --only see`; running it again replaces what was set before. Clicking with a modifier held takes `click` and `type`. The controlled computer enforces this, whatever the agent does.
- Text in password fields is left out where the app says it is one or masks it.
- Allowing a device doesn't allow its agents, and the other way round. `skybert deny my-laptop` takes away both, and `skybert deny --agents my-laptop` stops agents at once, in the middle of what they do. `skybert status` shows whose agents were active in the last minute.
- The permission is for a device, not for one program on it: whatever runs as you there can use it. If the device may also view the computer, that isn't limited by what its agents may do. Whether you are asked before each action is up to the agent.
- What is on the screen reaches the agent's model, and text on it may try to mislead the agent. Agents can use a computer that you use too, and whatever you are logged in to there.
- Agents can't use a Mac's login window, but they can use a lock screen.
- On a Mac, only its administrators can run agents that reach other computers.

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
| `SkybertKit` | Protocol, frame pacing, session routing, client and host sessions, and the MCP server. No Apple frameworks. |
| `SkybertMedia` | VideoToolbox encoder, sample buffers for the display layer. |
| `WiredBridge`, `Wired` | wired streams as SkybertKit streams; the built wired library. |
| `Host/skybertd`, `Host/Daemon` | Root daemon. Owns the wired node, so the Mac stays reachable across login and logout. |
| `Host/skybert-agent`, `Host/Agent` | One per login session, and one in the login window. Captures, encodes, posts input. |
| `Host/SkybertHost`, `Host/Support` | The Mac app, which shares and views, and the installer it runs. |
| `Host/Linux` | The Linux host: the daemon and an agent in one user service, and its command line. `CSkybert` holds the Wayland and FFmpeg parts, with protocol code generated by `wayland-scanner`. |
| `Viewer` | The app's place in the network, and a session with another computer, for both apps. |
| `Skybert` | The iOS app. |

A client opens two wired streams, `control@<mac>` and `video@<mac>`. A Mac has one identity in the network: the app's own until the service is installed, which then takes over its name and key. From then on the app asks the daemon to open the streams and relay the bytes. The daemon passes whole frames to the agent whose session is on screen, and when that changes it replays the client's hello to the next agent, which starts with a keyframe.

Agents use a third service, `agent@<mac>`, with an allow list of its own: one request per stream, such as a screenshot or a click, and one reply. The MCP server runs on the agent's side and asks the daemon there to open the streams.

wired has no datagrams, and a finished write only means QUIC has buffered the data. So the client acknowledges each frame, and the host skips pictures *before* encoding them while acknowledgements lag (`FramePacer`).

## Limits

- With FileVault on, nothing can reach the unlock screen after a cold boot. `sudo fdesetup authrestart` restarts past it.
- iOS suspends the app in the background; it reconnects when you return.
- Leaving a network on a device doesn't remove it from the network. Use `wired revoke <name>` on the anchor.
