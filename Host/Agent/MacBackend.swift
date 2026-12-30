import AppKit
import SkybertKit

/// This login session, as SkybertKit's host server sees it.
public final class MacBackend: HostBackend {
    public let kind: SessionKind
    private let injector: InputInjector
    private let watcher: ScreenWatcher

    /// Agents in the login window run as root; in a session, as its user.
    public static var currentKind: SessionKind { getuid() == 0 ? .loginWindow : .user }

    @MainActor
    public init(kind: SessionKind = MacBackend.currentKind) {
        self.kind = kind
        let injector = InputInjector()
        self.injector = injector
        watcher = ScreenWatcher(sharesClipboard: kind == .user, lastMove: { injector.lastMove })
    }

    public func state() async -> SessionState {
        kind == .loginWindow ? .loginWindow : .user(name: NSUserName())
    }

    public func displays() async throws -> [DisplayInfo] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        let names = await MainActor.run {
            NSScreen.screens.reduce(into: [CGDirectDisplayID: String]()) { names, screen in
                let key = NSDeviceDescriptionKey("NSScreenNumber")
                if let id = screen.deviceDescription[key] as? CGDirectDisplayID { names[id] = screen.localizedName }
            }
        }
        return ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }.map { id in
            let bounds = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let scale = mode.map { Double($0.pixelWidth) / Double(max($0.width, 1)) } ?? 1
            return DisplayInfo(
                id: id, name: names[id] ?? "Display", width: bounds.width, height: bounds.height, scale: scale)
        }
    }

    public func makeVideo(
        display: DisplayInfo, codec: VideoCodec, settings: VideoSettings, pump: VideoPump
    ) async throws -> any VideoSource {
        try requireScreenRecording()
        return try DisplayCapture(display: display, codec: codec, settings: settings, pump: pump) { [watcher] problem in
            Task { @MainActor in watcher.broadcast(.problem(problem)) }
        }
    }

    private func requireScreenRecording() throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedDescriptionKey: "Skybert needs the Screen Recording permission on the Mac.",
            ])
        }
    }

    public func screenshot(of display: DisplayInfo, region: ScreenRegion?, maxSide: Int) async throws -> Screenshot {
        try requireScreenRecording()
        return try await Still.capture(display, region: region, maxSide: maxSide)
    }

    public func input(_ event: InputEvent, display: UInt32) {
        // A serial queue, so events stay in order; tasks wouldn't promise that.
        DispatchQueue.main.async { [injector] in
            MainActor.assumeIsolated { injector.apply(event, display: display) }
        }
    }

    public func setClipboard(_ text: String) {
        DispatchQueue.main.async { [watcher] in MainActor.assumeIsolated { watcher.setClipboard(text) } }
    }

    public func events() -> AsyncStream<HostEvent> {
        AsyncStream { continuation in
            DispatchQueue.main.async { [watcher] in
                MainActor.assumeIsolated {
                    watcher.add(continuation)
                    if !AXIsProcessTrusted() {
                        continuation.yield(.problem("Skybert needs the Accessibility permission on the Mac to type and click."))
                    }
                }
            }
        }
    }
}

public enum AgentPermissions {
    public static var current: Permissions {
        Permissions(screenRecording: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted())
    }

    /// Shows the system's prompts, which also add the agent to the lists in System Settings.
    public static func request() {
        DispatchQueue.main.async {
            CGRequestScreenCaptureAccess()
            // kAXTrustedCheckOptionPrompt, which Swift 6 sees as unsafe shared state.
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
    }
}
