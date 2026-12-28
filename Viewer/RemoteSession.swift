import AVFoundation
import Observation
import SkybertKit
import SkybertMedia

/// How an app reaches the computers in its network.
@MainActor
public protocol Connector: AnyObject, Sendable {
    /// What the other computers know this one as.
    var deviceName: String { get }
    func dial(_ service: Service, on computer: String) async throws -> any ByteStream
    /// Several connections in a row have failed.
    func rejoin() async
    /// Whether traffic goes straight there rather than through a relay, if known.
    func isDirect(to computer: String) -> Bool?
}

/// Another computer's screen on this device. Reconnects until closed.
@MainActor @Observable
public final class RemoteSession: Identifiable {
    public enum Status: Equatable {
        case connecting
        case connected
        /// Between login sessions there.
        case switching
        case reconnecting(String)
        case refused(String)
    }

    public struct Stats: Equatable {
        public var fps = 0
        public var megabits = 0.0
        /// Capture there to handing the frame to the display layer here.
        public var delay: Double?
        public var roundTrip: Double?
        public var isDirect: Bool?
        public var size = ""
    }

    public let computer: String
    public private(set) var status = Status.connecting
    public private(set) var state: SessionState?
    public private(set) var displays: [DisplayInfo] = []
    public private(set) var activeDisplay: UInt32 = 0
    public private(set) var problem: String?
    public private(set) var stats = Stats()
    public private(set) var cursor: CursorShape?
    public var viewport = Viewport()
    /// Modifiers held from the on-screen bar.
    public private(set) var stickyModifiers: Set<KeyMap.Modifier> = []
    public var settings: VideoSettings {
        didSet {
            guard settings != oldValue else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: "video")
            session?.send(.video(settings))
        }
    }

    @ObservationIgnored public let layer = AVSampleBufferDisplayLayer()
    @ObservationIgnored private let network: any Connector
    @ObservationIgnored private var session: ClientSession?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var builder = SampleBuilder()
    @ObservationIgnored private var askedForKeyframe = 0.0
    @ObservationIgnored private var lastLocalMove = 0.0
    @ObservationIgnored private var frames: [(time: Double, bytes: Int, delay: Double?)] = []

    public init(computer: String, network: any Connector) {
        self.computer = computer
        self.network = network
        settings = UserDefaults.standard.data(forKey: "video")
            .flatMap { try? JSONDecoder().decode(VideoSettings.self, from: $0) } ?? VideoSettings()
        layer.videoGravity = .resize
    }

    // MARK: Connection

    public func start() {
        guard loop == nil else { return }
        loop = Task { await run() }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
        session?.close()
        session = nil
        stickyModifiers = []
    }

    /// iOS suspends the app soon after this; the computer should let go of held keys now.
    public func enterBackground() {
        stop()
        status = .reconnecting("Paused")
    }

    private func run() async {
        var failures = 0
        while !Task.isCancelled {
            let screen = Device.screenSize
            let hello = ClientHello(
                screenWidth: Int(screen.width), screenHeight: Int(screen.height), video: settings)
            let session = ClientSession(hello: hello) { [network, computer] service in
                try await network.dial(service, on: computer)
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
                reason = DialError.explain(error, computer: computer, deviceName: network.deviceName)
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
            // The computer may have moved to another session, which only knows the first hello.
            session?.send(.video(settings))
            sendPointer()
        case .displays(let displays, let active):
            use(displays, active: active)
            // The computer's pointer is still where it was; a click must land where ours is drawn.
            sendPointer()
        case .cursorShape(let shape):
            cursor = shape
        case .cursor(let x, let y):
            // Ours is newer than anything the computer reports while we are moving it.
            if MonotonicClock.now - lastLocalMove > 0.3 { viewport.setPointer(x: x, y: y) }
        case .clipboard(let text):
            Device.copy(text)
            #if os(macOS)
            clipboardSeen = Device.clipboardChange
            #endif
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
    public func updateStats() {
        let now = MonotonicClock.now
        frames.removeAll { $0.time < now - 1 }
        let delays = frames.compactMap(\.delay).sorted()
        stats = Stats(
            fps: frames.count, megabits: Double(frames.reduce(0) { $0 + $1.bytes } * 8) / 1_000_000,
            delay: delays.isEmpty ? nil : delays[delays.count / 2], roundTrip: session?.roundTrip,
            isDirect: network.isDirect(to: computer), size: builder.dimensions.map { "\($0.width)×\($0.height)" } ?? "")
    }

    public func selectDisplay(_ id: UInt32) { session?.send(.selectDisplay(id)) }

    // MARK: Input

    public func send(_ event: InputEvent) { session?.send(.input(event)) }

    private func sendPointer() { send(.pointer(x: viewport.pointerX, y: viewport.pointerY)) }

    /// By a distance in this view's points.
    public func movePointer(dx: Double, dy: Double) {
        lastLocalMove = MonotonicClock.now
        viewport.movePointer(dx: dx, dy: dy)
        sendPointer()
    }

    /// Puts the pointer at a position in the view.
    public func point(x: Double, y: Double) {
        lastLocalMove = MonotonicClock.now
        viewport.point(x: x, y: y)
        sendPointer()
    }

    public func button(_ button: PointerButton, down: Bool, clicks: Int = 1) {
        send(.button(button, down: down, clicks: clicks))
    }

    public func click(_ button: PointerButton, clicks: Int = 1) {
        self.button(button, down: true, clicks: clicks)
        self.button(button, down: false, clicks: clicks)
    }

    public func scroll(dx: Double, dy: Double) { send(.scroll(dx: dx / viewport.scale, dy: dy / viewport.scale)) }

    public func key(_ usage: UInt16, down: Bool) { send(.key(usage: usage, down: down)) }

    /// A key from the on-screen keyboard or bar, with the modifiers held there, which it uses up.
    public func press(_ usage: UInt16, shift: Bool = false) {
        let addsShift = shift && !stickyModifiers.contains(.shift)
        if addsShift { key(KeyMap.usage(for: .shift), down: true) }
        key(usage, down: true)
        key(usage, down: false)
        if addsShift { key(KeyMap.usage(for: .shift), down: false) }
        releaseModifiers()
    }

    public func type(_ text: String) {
        if !stickyModifiers.isEmpty, text.count == 1, let stroke = KeyMap.usage(typing: Character(text)) {
            return press(stroke.usage, shift: stroke.shift)
        }
        releaseModifiers()
        send(.text(text))
    }

    public func toggle(_ modifier: KeyMap.Modifier) {
        let down = stickyModifiers.insert(modifier).inserted
        if !down { stickyModifiers.remove(modifier) }
        key(KeyMap.usage(for: modifier), down: down)
    }

    private func releaseModifiers() {
        for modifier in stickyModifiers { key(KeyMap.usage(for: modifier), down: false) }
        stickyModifiers = []
    }

    /// Sends this device's clipboard to the computer. iOS asks the user first.
    public func sendClipboard() {
        if let text = Device.copiedText { session?.send(.clipboard(text)) }
    }

    #if os(macOS)
    /// The clipboard as this session last sent or received it. What was copied before the
    /// session began stays on this Mac.
    @ObservationIgnored private var clipboardSeen = Device.clipboardChange

    /// Sends what was copied on this Mac since.
    public func shareClipboard() {
        guard status == .connected, clipboardSeen != Device.clipboardChange else { return }
        clipboardSeen = Device.clipboardChange
        if let text = Device.shareableText { session?.send(.clipboard(text)) }
    }
    #endif
}
