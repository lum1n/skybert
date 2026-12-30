import CSkybert
import Foundation
import SkybertKit

public struct LinuxError: LocalizedError {
    public let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The user's Wayland session, as SkybertKit's host server sees it.
///
/// It connects to the compositor when a client needs it and lets go after the last one, so the
/// service can start before the session does and outlive it.
public final class LinuxBackend: HostBackend, @unchecked Sendable {
    // Everything below is only touched on `queue`, where the callbacks from C also run.
    private let queue = DispatchQueue(label: "skybert.desktop", qos: .userInteractive)
    private var desktop: OpaquePointer?
    private var source: DispatchSourceRead?
    private var clients: [UUID: AsyncStream<HostEvent>.Continuation] = [:]
    private var lastMove = 0.0
    private var shape: CursorShape?
    private var clipboard = Data()
    /// Reading and writing pipes to other apps, which may take their time.
    private let pipes = DispatchQueue(label: "skybert.clipboard", attributes: .concurrent)

    /// Reading apps' contents waits for them.
    private let reading = DispatchQueue(label: "skybert.accessibility")
    /// Only touched on `reading`.
    private let reader = ScreenReader<Accessible>()

    static let clipboardLimit = 1 << 20

    public init() {
        // An app that stops reading what it pastes would otherwise end the service.
        signal(SIGPIPE, SIG_IGN)
    }

    deinit { desktop.map(sky_desktop_close) }

    // MARK: HostBackend

    public func state() async -> SessionState { .user(name: NSUserName()) }

    public func displays() async throws -> [DisplayInfo] {
        try await withCheckedThrowingContinuation { done in
            queue.async { done.resume(with: Result { try self.listDisplays() }) }
        }
    }

    public func makeVideo(
        display: DisplayInfo, codec: VideoCodec, settings: VideoSettings, pump: VideoPump
    ) async throws -> any VideoSource {
        queue.async { if let desktop = try? self.connect() { sky_desktop_wake_displays(desktop) } }
        return ScreenCapture(display: display, codec: codec, settings: settings, pump: pump) { [self] problem in
            queue.async { self.broadcast(.problem(problem)) }
        }
    }

    public func screenshot(of display: DisplayInfo, region: ScreenRegion?, maxSide: Int) async throws -> Screenshot {
        queue.async { if let desktop = try? self.connect() { sky_desktop_wake_displays(desktop) } }
        // It waits for the compositor, so on a thread of its own.
        return try await withCheckedThrowingContinuation { done in
            let thread = Thread {
                done.resume(with: Result { try Still.capture(display, region: region, maxSide: maxSide) })
            }
            thread.name = "skybert.screenshot"
            thread.start()
        }
    }

    public func readScreen(window: Int?, find: String?) async throws -> ScreenText {
        try await withAccessibility { try self.reader.read($0, window: window, find: find) }
    }

    public func act(_ action: ElementAction, on element: Int) async throws {
        try await withAccessibility { try self.reader.act(action, on: element, $0) }
    }

    private func withAccessibility<T: Sendable>(_ body: @escaping @Sendable (Accessibility) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { done in
            reading.async {
                done.resume(with: Result { try body(Accessibility { self.input($0, display: 0) }) })
            }
        }
    }

    public func input(_ event: InputEvent, display: UInt32) {
        queue.async { if let desktop = try? self.connect() { self.apply(event, display: display, to: desktop) } }
    }

    public func setClipboard(_ text: String) {
        let data = Data(text.utf8)
        guard data.count <= Self.clipboardLimit else { return }
        queue.async {
            guard let desktop = try? self.connect() else { return }
            self.clipboard = data
            sky_desktop_copy(desktop)
        }
    }

    public func events() -> AsyncStream<HostEvent> {
        AsyncStream { continuation in
            let id = UUID()
            continuation.onTermination = { _ in self.queue.async { self.remove(id) } }
            queue.async {
                self.clients[id] = continuation
                _ = try? self.connect()
                if let shape = self.shape { continuation.yield(.cursorShape(shape)) }
            }
        }
    }

    // MARK: On `queue`

    private func connect() throws -> OpaquePointer {
        if let desktop { return desktop }
        let socket = try WaylandSession.socket()
        var events = sky_events()
        events.context = Unmanaged.passUnretained(self).toOpaque()
        events.displays_changed = { LinuxBackend.from($0).broadcast(.displaysChanged) }
        events.cursor = { LinuxBackend.from($0).cursorMoved(display: $1, x: $2, y: $3) }
        events.cursor_shape = { context, png, size, width, height, x, y in
            guard let png else { return }
            LinuxBackend.from(context).cursorChanged(CursorShape(
                png: Data(bytes: png, count: size), width: width, height: height, hotspotX: x, hotspotY: y))
        }
        events.copied = { LinuxBackend.from($0).copied(from: $1) }
        events.pasting = { LinuxBackend.from($0).paste(to: $1) }
        let new = try withError { sky_desktop_open(socket, events, $0) }
        desktop = new
        let source = DispatchSource.makeReadSource(fileDescriptor: sky_desktop_fd(new), queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, let desktop = self.desktop else { return }
            if !sky_desktop_dispatch(desktop) {
                self.disconnect()
                self.broadcast(.problem("The desktop session ended."))
            }
        }
        // Dispatch must be done with the connection before it is closed.
        source.setCancelHandler { sky_desktop_close(new) }
        source.resume()
        self.source = source
        // What came while connecting.
        _ = sky_desktop_dispatch(new)
        return new
    }

    private static func from(_ context: UnsafeMutableRawPointer?) -> LinuxBackend {
        Unmanaged<LinuxBackend>.fromOpaque(context!).takeUnretainedValue()
    }

    private func disconnect() {
        desktop = nil
        shape = nil
        source?.cancel()
        source = nil
    }

    private func remove(_ id: UUID) {
        clients[id] = nil
        // What a client copied is gone from the clipboard once we leave.
        guard clients.isEmpty, let desktop, !sky_desktop_owns_clipboard(desktop) else { return }
        disconnect()
    }

    private func broadcast(_ event: HostEvent) { for client in clients.values { client.yield(event) } }

    private func listDisplays() throws -> [DisplayInfo] {
        let desktop = try connect()
        var found = [sky_display](repeating: sky_display(), count: 16)
        let count = sky_desktop_displays(desktop, &found, found.count)
        return found.prefix(count).map {
            DisplayInfo(id: $0.id, name: name(of: $0), width: $0.width, height: $0.height, scale: $0.scale)
        }
    }

    private func cursorMoved(display: UInt32, x: Double, y: Double) {
        // The client already shows its own movement; an echo would pull the pointer back.
        guard MonotonicClock.now - lastMove > 0.3 else { return }
        broadcast(.cursor(display: display, x: x, y: y))
    }

    private func cursorChanged(_ new: CursorShape) {
        guard new != shape, new.png.count < 512 * 1024 else { return }
        shape = new
        broadcast(.cursorShape(new))
    }

    private func copied(from fd: Int32) {
        pipes.async {
            defer { close(fd) }
            guard let data = readAll(fd, limit: Self.clipboardLimit, timeout: 5), !data.isEmpty,
                  let text = String(data: data, encoding: .utf8)
            else { return }
            self.queue.async { self.broadcast(.clipboard(text)) }
        }
    }

    private func paste(to fd: Int32) {
        let data = clipboard
        pipes.async { try? FileHandle(fileDescriptor: fd, closeOnDealloc: true).write(contentsOf: data) }
    }

    private func apply(_ event: InputEvent, display: UInt32, to desktop: OpaquePointer) {
        switch event {
        case .pointer(let x, let y):
            guard x.isFinite, y.isFinite else { return }
            lastMove = MonotonicClock.now
            sky_desktop_move(desktop, display, x, y)
        case .button(let button, let down, _):
            // From linux/input-event-codes.h.
            let code: UInt32 = switch button {
            case .left: 0x110
            case .right: 0x111
            case .middle: 0x112
            }
            sky_desktop_button(desktop, code, down)
        case .scroll(let dx, let dy):
            guard dx.isFinite, dy.isFinite else { return }
            func distance(_ value: Double) -> Double { min(max(-value, -10_000), 10_000) }
            sky_desktop_scroll(desktop, distance(dx), distance(dy))
        case .key(let usage, let down):
            if let key = KeyMap.evdevKey(for: usage) { sky_desktop_key(desktop, UInt32(key), down) }
        case .text(let text):
            let characters = text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.map(\.value)
            sky_desktop_type(desktop, characters, characters.count)
        }
    }
}

/// Nil if it is larger than `limit` or takes longer than `timeout` seconds between two parts.
private func readAll(_ fd: Int32, limit: Int, timeout: Int32) -> Data? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&waiting, 1, timeout * 1000) > 0 else { return nil }
        let n = read(fd, &buffer, buffer.count)
        if n == 0 { return data }
        guard n > 0, data.count + n <= limit else { return nil }
        data.append(contentsOf: buffer[0..<n])
    }
}

func name(of display: sky_display) -> String {
    withUnsafeBytes(of: display.name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
}

/// Calls something that returns nil and describes why in a buffer.
func withError(_ body: (UnsafeMutablePointer<CChar>) -> OpaquePointer?) throws -> OpaquePointer {
    var message = [CChar](repeating: 0, count: Int(SKY_ERROR_SIZE))
    guard let made = body(&message) else {
        throw LinuxError(String(decoding: message.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
    }
    return made
}

enum WaylandSession {
    /// The session's socket. The service may be older than the session, and so not have its environment.
    static func socket() throws -> String {
        let environment = ProcessInfo.processInfo.environment
        let directory = environment["XDG_RUNTIME_DIR"] ?? "/run/user/\(getuid())"
        func answers(_ path: String) -> Bool { (try? UnixSocket.connect(to: path)) != nil }
        if let name = environment["WAYLAND_DISPLAY"], !name.isEmpty {
            let path = name.hasPrefix("/") ? name : "\(directory)/\(name)"
            if answers(path) { return path }
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        for name in names.sorted() where name.hasPrefix("wayland-") && !name.hasSuffix(".lock") {
            if answers("\(directory)/\(name)") { return "\(directory)/\(name)" }
        }
        throw LinuxError("nobody is logged in to a Wayland desktop")
    }
}
