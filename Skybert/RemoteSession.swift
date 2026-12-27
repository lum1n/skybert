import AVFoundation
import Observation
import SkybertKit
import SkybertMedia
import SwiftUI
import UIKit
import Wired

/// A Mac's screen on this device. Reconnects until closed.
@MainActor @Observable
final class RemoteSession: Identifiable {
    enum Status: Equatable {
        case connecting
        case connected
        /// Between login sessions on the Mac.
        case switching
        case reconnecting(String)
        case refused(String)
    }

    struct Stats: Equatable {
        var fps = 0
        var megabits = 0.0
        /// Capture on the Mac to handing the frame to the display layer here.
        var delay: Double?
        var roundTrip: Double?
        var path: PathKind?
        var size = ""
    }

    let mac: String
    private(set) var status = Status.connecting
    private(set) var state: SessionState?
    private(set) var displays: [DisplayInfo] = []
    private(set) var activeDisplay: UInt32 = 0
    private(set) var problem: String?
    private(set) var stats = Stats()
    private(set) var cursor: (image: UIImage, shape: CursorShape)?
    var viewport = Viewport()
    /// Modifiers held from the on-screen bar.
    private(set) var stickyModifiers: Set<KeyMap.Modifier> = []
    var settings: VideoSettings {
        didSet {
            guard settings != oldValue else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: "video")
            session?.send(.video(settings))
        }
    }

    @ObservationIgnored let layer = AVSampleBufferDisplayLayer()
    @ObservationIgnored private let network: Network
    @ObservationIgnored private var session: ClientSession?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var builder = SampleBuilder()
    @ObservationIgnored private var askedForKeyframe = 0.0
    @ObservationIgnored private var lastLocalMove = 0.0
    @ObservationIgnored private var frames: [(time: Double, bytes: Int, delay: Double?)] = []

    init(mac: String, network: Network) {
        self.mac = mac
        self.network = network
        settings = UserDefaults.standard.data(forKey: "video")
            .flatMap { try? JSONDecoder().decode(VideoSettings.self, from: $0) } ?? VideoSettings()
        layer.videoGravity = .resize
    }

    // MARK: Connection

    func start() {
        guard loop == nil else { return }
        loop = Task { await run() }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        session?.close()
        session = nil
        stickyModifiers = []
    }

    /// iOS suspends the app soon after this; the Mac should let go of held keys now.
    func enterBackground() {
        stop()
        status = .reconnecting("Paused")
    }

    private func run() async {
        var failures = 0
        while !Task.isCancelled {
            let screen = UIScreen.main.nativeBounds
            let hello = ClientHello(
                screenWidth: Int(screen.width), screenHeight: Int(screen.height), video: settings)
            let session = ClientSession(hello: hello) { [network, mac] service in
                try await network.dial(service, on: mac)
            }
            self.session = session
            var reason = "The connection was lost."
            do {
                try await session.start()
                for await event in session.events {
                    switch event {
                    case .message(let message):
                        if case .welcome = message { failures = 0 }
                        receive(message)
                    case .frame(let frame): show(frame, from: session)
                    case .ended(let why): reason = why ?? reason
                    }
                }
            } catch {
                reason = error.localizedDescription
            }
            session.close()
            if Task.isCancelled { return }
            if case .refused = status { return }
            status = .reconnecting(reason)
            stickyModifiers = []
            failures += 1
            // A node that lived through a suspension or a network change may never dial again.
            if failures % 3 == 2 { await network.rejoin() }
            try? await Task.sleep(for: .seconds(min(Double(failures), 5)))
        }
    }

    private func receive(_ message: HostMessage) {
        switch message {
        case .welcome(let welcome):
            status = .connected
            state = welcome.state
            problem = nil
            stickyModifiers = []
            use(welcome.displays, active: welcome.activeDisplay)
            // The Mac may have moved to another session, which only knows the first hello.
            session?.send(.video(settings))
            sendPointer()
        case .displays(let displays, let active):
            use(displays, active: active)
            // The Mac's pointer is still where it was; a click must land where ours is drawn.
            sendPointer()
        case .cursorShape(let shape):
            cursor = UIImage(data: shape.png).map { ($0, shape) }
        case .cursor(let x, let y):
            // Ours is newer than anything the Mac reports while we are moving it.
            if MonotonicClock.now - lastLocalMove > 0.3 { viewport.setPointer(x: x, y: y) }
        case .clipboard(let text): UIPasteboard.general.string = text
        case .state(let new):
            state = new
            if new == .switching { status = .switching }
        case .problem(let text): problem = text
        case .refused(let why): status = .refused(why)
        case .pong: break
        }
    }

    private func use(_ displays: [DisplayInfo], active: UInt32) {
        self.displays = displays
        activeDisplay = active
        if let display = displays.first(where: { $0.id == active }) {
            viewport.setRemote(width: display.width, height: display.height)
        }
    }

    // MARK: Video

    private func show(_ frame: VideoFrame, from session: ClientSession) {
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            builder.reset()
        }
        let sample = try? builder.sample(for: frame)
        if let sample {
            renderer.enqueue(sample)
        } else if MonotonicClock.now - askedForKeyframe > 0.5 {
            askedForKeyframe = MonotonicClock.now
            session.send(.needsKeyframe)
        }
        // Acknowledged either way: the host only wants to know it got here.
        let delay = session.displayed(frame)
        note(bytes: frame.data.count, delay: delay)
    }

    private func note(bytes: Int, delay: Double?) {
        frames.append((MonotonicClock.now, bytes, delay))
    }

    /// Once a second, from the stats overlay.
    func updateStats() {
        let now = MonotonicClock.now
        frames.removeAll { $0.time < now - 1 }
        let delays = frames.compactMap(\.delay).sorted()
        stats = Stats(
            fps: frames.count, megabits: Double(frames.reduce(0) { $0 + $1.bytes } * 8) / 1_000_000,
            delay: delays.isEmpty ? nil : delays[delays.count / 2], roundTrip: session?.roundTrip,
            path: network.path(to: mac), size: builder.dimensions.map { "\($0.width)×\($0.height)" } ?? "")
    }

    func selectDisplay(_ id: UInt32) { session?.send(.selectDisplay(id)) }

    // MARK: Input

    private func send(_ event: InputEvent) { session?.send(.input(event)) }

    private func sendPointer() { send(.pointer(x: viewport.pointerX, y: viewport.pointerY)) }

    /// By a distance in this view's points.
    func movePointer(dx: Double, dy: Double) {
        lastLocalMove = MonotonicClock.now
        viewport.movePointer(dx: dx, dy: dy)
        sendPointer()
    }

    func button(_ button: PointerButton, down: Bool, clicks: Int = 1) {
        send(.button(button, down: down, clicks: clicks))
    }

    func click(_ button: PointerButton, clicks: Int = 1) {
        self.button(button, down: true, clicks: clicks)
        self.button(button, down: false, clicks: clicks)
    }

    func scroll(dx: Double, dy: Double) { send(.scroll(dx: dx / viewport.scale, dy: dy / viewport.scale)) }

    func key(_ usage: UInt16, down: Bool) { send(.key(usage: usage, down: down)) }

    /// A key from the on-screen keyboard or bar, with the modifiers held there, which it uses up.
    func press(_ usage: UInt16, shift: Bool = false) {
        let addsShift = shift && !stickyModifiers.contains(.shift)
        if addsShift { key(KeyMap.usage(for: .shift), down: true) }
        key(usage, down: true)
        key(usage, down: false)
        if addsShift { key(KeyMap.usage(for: .shift), down: false) }
        releaseModifiers()
    }

    func type(_ text: String) {
        if !stickyModifiers.isEmpty, text.count == 1, let stroke = KeyMap.usage(typing: Character(text)) {
            return press(stroke.usage, shift: stroke.shift)
        }
        releaseModifiers()
        send(.text(text))
    }

    func toggle(_ modifier: KeyMap.Modifier) {
        let down = stickyModifiers.insert(modifier).inserted
        if !down { stickyModifiers.remove(modifier) }
        key(KeyMap.usage(for: modifier), down: down)
    }

    private func releaseModifiers() {
        for modifier in stickyModifiers { key(KeyMap.usage(for: modifier), down: false) }
        stickyModifiers = []
    }

    /// Sends this device's clipboard to the Mac. iOS asks the user first.
    func sendClipboard() {
        if let text = UIPasteboard.general.string { session?.send(.clipboard(text)) }
    }
}
