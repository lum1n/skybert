import Foundation

/// What the platform gives a host session: a screen to capture and somewhere to send input.
public protocol HostBackend: Sendable {
    func state() async -> SessionState
    func displays() async throws -> [DisplayInfo]
    /// Captures and encodes `display`, asking `pump` before each picture.
    func makeVideo(display: DisplayInfo, codec: VideoCodec, settings: VideoSettings, pump: VideoPump)
        async throws -> any VideoSource
    /// Applies input in the order given, on `display`.
    func input(_ event: InputEvent, display: UInt32)
    func setClipboard(_ text: String)
    /// A picture of the display as it is now, or of `region` of it, in points. Without the pointer.
    func screenshot(of display: DisplayInfo, region: ScreenRegion?, maxSide: Int) async throws -> Screenshot
    /// See `ScreenReader`.
    func readScreen(window: Int?, find: String?) async throws -> ScreenText
    func act(_ action: ElementAction, on element: Int) async throws
    /// Cursor, clipboard and display changes, until the consumer stops.
    func events() -> AsyncStream<HostEvent>
}

extension HostBackend {
    public func readScreen(window: Int?, find: String?) async throws -> ScreenText {
        throw DialError("That computer can't read its screen as text.")
    }
    public func act(_ action: ElementAction, on element: Int) async throws {
        throw DialError("That computer can't read its screen as text.")
    }
}

public protocol VideoSource: Sendable {
    func start() async throws
    /// The link has room again: send the latest picture if it was skipped.
    func windowOpened()
    /// Send the latest picture again: the client lost it, and a still screen won't bring another.
    func refresh()
    func stop() async
}

public enum HostEvent: Sendable, Equatable {
    case cursorShape(CursorShape)
    case cursor(display: UInt32, x: Double, y: Double)
    case clipboard(String)
    case displaysChanged
    case problem(String)
}

/// Encoded output for one admitted picture.
public struct EncodedPicture: Sendable {
    public var isKeyframe: Bool
    public var parameterSets: [Data]
    public var data: Data

    public init(isKeyframe: Bool, parameterSets: [Data], data: Data) {
        self.isKeyframe = isKeyframe
        self.parameterSets = parameterSets
        self.data = data
    }
}

/// Between a video source and the video stream: admits pictures and writes what they encode to.
/// Callable from capture and encoder queues.
public final class VideoPump: Sendable {
    public typealias Admission = FramePacer.Admission

    public let display: UInt32
    public let codec: VideoCodec
    let epoch = UInt32.random(in: 0...UInt32.max)
    private let pacer: Locked<FramePacer>
    private let outgoing: AsyncStream<VideoFrame>.Continuation
    private let writer: Task<Void, Never>

    init(display: UInt32, codec: VideoCodec, settings: VideoSettings, stream: FrameStream) {
        self.display = display
        self.codec = codec
        let pacer = Locked(FramePacer(maxBitrate: settings.maxBitrate))
        self.pacer = pacer
        let (frames, continuation) = AsyncStream.makeStream(of: VideoFrame.self)
        outgoing = continuation
        writer = Task {
            for await frame in frames {
                let data = frame.encoded()
                do { try await stream.write(data) } catch { break }
                pacer.withLock { $0.written(frame.sequence, bytes: data.count) }
            }
        }
    }

    /// Nil: don't encode this picture now, but keep it for `VideoSource.windowOpened()`.
    public func admit() -> Admission? {
        pacer.withLock { $0.admit(now: MonotonicClock.now) }
    }

    /// The encoder is done with an admitted picture; nil if it produced nothing.
    public func finish(_ admission: Admission, captureTime: Double, _ picture: EncodedPicture?) {
        guard let picture else { return pacer.withLock { $0.dropped(admission) } }
        outgoing.yield(VideoFrame(
            codec: codec, isKeyframe: picture.isKeyframe, display: display, epoch: epoch,
            sequence: admission.sequence, captureTime: captureTime, parameterSets: picture.parameterSets,
            data: picture.data))
    }

    func displayed(epoch: UInt32, sequence: UInt32) {
        guard epoch == self.epoch else { return }
        pacer.withLock { $0.displayed(sequence, now: MonotonicClock.now) }
    }

    /// The next picture must stand on its own: the client lost the last, or the encoder is new.
    public func requestKeyframe() { pacer.withLock { $0.requestKeyframe() } }

    func stop() {
        outgoing.finish()
        writer.cancel()
    }
}

/// Serves clients in one login session. The agent hands it streams from the daemon, or, when it
/// runs on its own, straight from wired.
public actor HostServer {
    private let backend: any HostBackend
    private let agents: AgentServer
    private var clients: [UUID: HostClient] = [:]

    public init(backend: any HostBackend) {
        self.backend = backend
        agents = AgentServer(backend: backend)
    }

    public func serve(_ stream: any ByteStream, service: Service, peer: String) async {
        let frames = FrameStream(stream, limit: service.frameLimit)
        switch service {
        case .control: await serveControl(frames, peer: peer)
        case .video: await serveVideo(frames, peer: peer)
        case .agent: await agents.serve(frames)
        }
        frames.close()
    }

    private func serveControl(_ frames: FrameStream, peer: String) async {
        guard let first = try? await frames.next(),
              case .hello(let hello)? = try? Wire.decode(ClientMessage.self, from: first)
        else { return }
        guard hello.version == SkybertProtocol.version else {
            let which = hello.version < SkybertProtocol.version ? "the app on this device" : "Skybert on the computer"
            if let refusal = try? Wire.encode(HostMessage.refused("Update \(which) to connect.")) {
                try? await frames.write(refusal)
            }
            return
        }
        let client = HostClient(peer: peer, hello: hello, control: frames, backend: backend)
        clients[hello.session] = client
        await client.run()
        if clients[hello.session] === client { clients[hello.session] = nil }
    }

    private func serveVideo(_ frames: FrameStream, peer: String) async {
        guard let first = try? await frames.next(), let hello = try? Wire.decode(VideoHello.self, from: first) else {
            return
        }
        // The control stream may still be on its way.
        let deadline = MonotonicClock.now + 10
        while clients[hello.session] == nil, MonotonicClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard let client = clients[hello.session], client.peer == peer else { return }
        await client.attachVideo(frames)
        // The client sends nothing more; this waits for the stream to end.
        while (try? await frames.next()) != nil {}
        await client.detachVideo(frames)
    }
}

actor HostClient {
    nonisolated let peer: String
    private let hello: ClientHello
    private let control: FrameStream
    private let backend: any HostBackend
    private let outbox: Outbox
    private var settings: VideoSettings
    private var displays: [DisplayInfo] = []
    private var display: UInt32 = 0
    private var held = HeldInputs()
    private var video: FrameStream?
    private var pump: VideoPump?
    private var source: (any VideoSource)?
    /// Video restarts run one after another.
    private var restart: Task<Void, Never>?
    /// A restart that hasn't begun yet will see any change made until then.
    private var restartQueued = false
    /// Set once displays are known; video attached before that starts then.
    private var ready = false
    private var ended = false
    private var lastHeard = MonotonicClock.now
    /// Clients ping every second. One this quiet is gone, and mustn't keep a key or button held.
    static let silence = 10.0

    init(peer: String, hello: ClientHello, control: FrameStream, backend: any HostBackend) {
        self.peer = peer
        self.hello = hello
        self.control = control
        self.backend = backend
        settings = hello.video.clamped
        outbox = Outbox(control)
    }

    func run() async {
        await loadDisplays()
        outbox.send(.welcome(Welcome(state: await backend.state(), displays: displays, activeDisplay: display)))
        ready = true
        restartVideo()
        let events = Task { [backend] in
            for await event in backend.events() { await self.handle(event) }
        }
        let watchdog = Task {
            while !Task.isCancelled, MonotonicClock.now - self.lastHeard < Self.silence {
                try? await Task.sleep(for: .seconds(1))
            }
            self.control.close()
        }
        while let frame = try? await control.next() {
            lastHeard = MonotonicClock.now
            // Messages from a newer client that this version doesn't know are skipped.
            if let message = try? Wire.decode(ClientMessage.self, from: frame) { handle(message) }
        }
        ended = true
        events.cancel()
        watchdog.cancel()
        for event in held.releaseAll() { backend.input(event, display: display) }
        video?.close()
        video = nil
        restartVideo()
        await restart?.value
        outbox.stop()
    }

    func attachVideo(_ stream: FrameStream) {
        guard !ended else { return stream.close() }
        video?.close()
        video = stream
        restartVideo()
    }

    func detachVideo(_ stream: FrameStream) {
        guard video === stream else { return }
        video = nil
        restartVideo()
    }

    private func handle(_ message: ClientMessage) {
        switch message {
        case .hello: break
        case .input(let event):
            held.note(event)
            backend.input(event, display: display)
        case .clipboard(let text): backend.setClipboard(text)
        case .selectDisplay(let id):
            guard id != display, displays.contains(where: { $0.id == id }) else { return }
            display = id
            outbox.send(.displays(displays, active: display))
            restartVideo()
        case .video(let new):
            guard new.clamped != settings else { return }
            settings = new.clamped
            restartVideo()
        case .displayed(let epoch, let sequence):
            pump?.displayed(epoch: epoch, sequence: sequence)
            source?.windowOpened()
        case .needsKeyframe:
            pump?.requestKeyframe()
            source?.refresh()
        case .ping(let time): outbox.send(.pong(time: time, hostTime: MonotonicClock.now))
        }
    }

    private func handle(_ event: HostEvent) async {
        switch event {
        case .cursorShape(let shape): outbox.send(.cursorShape(shape))
        case .cursor(let id, let x, let y): if id == display { outbox.send(.cursor(x: x, y: y)) }
        case .clipboard(let text): outbox.send(.clipboard(text))
        case .problem(let text): outbox.send(.problem(text))
        case .displaysChanged:
            let before = displays.first { $0.id == display }
            await loadDisplays()
            outbox.send(.displays(displays, active: display))
            if displays.first(where: { $0.id == display }) != before { restartVideo() }
        }
    }

    private func loadDisplays() async {
        do {
            displays = try await backend.displays()
        } catch {
            displays = []
            outbox.send(.problem("The computer can't list its displays: \(error.localizedDescription)"))
        }
        if !displays.contains(where: { $0.id == display }) { display = displays.first?.id ?? 0 }
    }

    private func restartVideo() {
        guard ready, !restartQueued else { return }
        restartQueued = true
        let previous = restart
        restart = Task {
            await previous?.value
            await self.replaceSource()
        }
    }

    private func replaceSource() async {
        restartQueued = false
        let old = source
        pump?.stop()
        source = nil
        pump = nil
        await old?.stop()
        guard let video, let info = displays.first(where: { $0.id == display }) else { return }
        var failure: Error?
        // The client's favourite first; not every computer encodes every codec.
        for codec in hello.codecs {
            let pump = VideoPump(display: info.id, codec: codec, settings: settings, stream: video)
            do {
                let source = try await backend.makeVideo(display: info, codec: codec, settings: settings, pump: pump)
                // Acks must find the source before the first frame can go out.
                self.pump = pump
                self.source = source
                try await source.start()
                return
            } catch {
                failure = failure ?? error
                let failed = self.source
                self.pump = nil
                self.source = nil
                pump.stop()
                await failed?.stop()
            }
        }
        if let failure {
            outbox.send(.problem("The computer can't share its screen: \(failure.localizedDescription)"))
        }
    }
}

/// Writes control messages in order. Cursor positions the stream has no time for are dropped.
final class Outbox: Sendable {
    private struct State {
        var queue: [HostMessage] = []
        var writing = false
        var stopped = false
    }

    private let state = Locked(State())
    private let stream: FrameStream

    init(_ stream: FrameStream) { self.stream = stream }

    func send(_ message: HostMessage) {
        let start = state.withLock { state in
            guard !state.stopped else { return false }
            if case .cursor = message, case .cursor? = state.queue.last { state.queue.removeLast() }
            state.queue.append(message)
            defer { state.writing = true }
            return !state.writing
        }
        if start { Task { await drain() } }
    }

    func stop() {
        state.withLock {
            $0.stopped = true
            $0.queue = []
        }
    }

    private func drain() async {
        while let message = state.withLock({ state -> HostMessage? in
            guard !state.queue.isEmpty else {
                state.writing = false
                return nil
            }
            return state.queue.removeFirst()
        }) {
            // The client drops the connection over a larger message, such as a huge clipboard.
            guard let data = try? Wire.encode(message), data.count <= FrameStream.controlLimit else { continue }
            do { try await stream.write(data) } catch { return stop() }
        }
    }
}
