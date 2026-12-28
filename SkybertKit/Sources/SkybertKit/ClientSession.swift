import Foundation

public enum ClientEvent: Sendable {
    case message(HostMessage)
    case frame(VideoFrame)
    /// The connection is over; make a new session to reconnect.
    case ended(String?)
}

/// One connection to a computer: its control and video streams.
public final class ClientSession: Sendable {
    public typealias Dial = @Sendable (Service) async throws -> any ByteStream

    private struct State {
        var control: FrameStream?
        var video: FrameStream?
        var tasks: [Task<Void, Never>] = []
        var closed = false
        var clock = ClockSync()
        var lastHeard = MonotonicClock.now
        /// Between login sessions nobody answers pings.
        var switching = false
    }

    /// Without an answer for this long, the connection counts as lost.
    static let silence = 6.0

    public let events: AsyncStream<ClientEvent>
    private let continuation: AsyncStream<ClientEvent>.Continuation
    private let outbox: AsyncStream<ClientMessage>.Continuation
    private let outgoing: AsyncStream<ClientMessage>
    private let state = Locked(State())
    private let hello: ClientHello
    private let dial: Dial

    public init(hello: ClientHello, dial: @escaping Dial) {
        self.hello = hello
        self.dial = dial
        (events, continuation) = AsyncStream.makeStream(of: ClientEvent.self)
        (outgoing, outbox) = AsyncStream.makeStream(of: ClientMessage.self)
    }

    /// Dials both streams. Events follow until `.ended`.
    public func start() async throws {
        do {
            let control = FrameStream(try await dial(.control), limit: FrameStream.controlLimit)
            try adopt { $0.control = control } orClose: { control.close() }
            try await control.write(Wire.encode(ClientMessage.hello(hello)))
            let video = FrameStream(try await dial(.video), limit: FrameStream.videoLimit)
            try adopt { $0.video = video } orClose: { video.close() }
            try await video.write(Wire.encode(VideoHello(session: hello.session)))
            run(control: control, video: video)
        } catch {
            close()
            throw error
        }
    }

    /// Messages go out in the order sent.
    public func send(_ message: ClientMessage) { outbox.yield(message) }

    public func close() { finish(nil) }

    public var roundTrip: Double? { state.withLock { $0.clock.roundTrip } }

    /// Tells the host the frame is on screen. Returns the time since it was captured, once known.
    @discardableResult
    public func displayed(_ frame: VideoFrame) -> Double? {
        send(.displayed(epoch: frame.epoch, sequence: frame.sequence))
        return state.withLock { $0.clock.delay(from: frame.captureTime, to: MonotonicClock.now) }
    }

    /// Returns false once the host has been silent for too long.
    private func ping() -> Bool {
        let now = MonotonicClock.now
        send(.ping(time: now))
        return state.withLock { $0.switching || now - $0.lastHeard < Self.silence }
    }

    private func note(_ message: HostMessage) {
        let now = MonotonicClock.now
        state.withLock { state in
            state.lastHeard = now
            switch message {
            case .pong(let sent, let hostTime): state.clock.pong(sent: sent, hostTime: hostTime, received: now)
            case .welcome: state.switching = false
            case .state(let session): state.switching = session == .switching
            default: break
            }
        }
    }

    private func adopt(_ store: (inout State) -> Void, orClose: () -> Void) throws {
        let closed = state.withLock { state in
            if !state.closed { store(&state) }
            return state.closed
        }
        if closed {
            orClose()
            throw CancellationError()
        }
    }

    private func run(control: FrameStream, video: FrameStream) {
        state.withLock { $0.lastHeard = MonotonicClock.now }
        let tasks = [
            Task { [self] in
                while !Task.isCancelled {
                    guard ping() else { return finish("The computer stopped answering.") }
                    try? await Task.sleep(for: .seconds(1))
                }
            },
            Task { [self] in
                for await message in outgoing {
                    // The host drops the connection over a larger message, such as a huge clipboard.
                    guard let data = try? Wire.encode(message), data.count <= FrameStream.controlLimit else { continue }
                    do { try await control.write(data) } catch { return finish("The connection was lost.") }
                }
            },
            Task { [self] in
                var reason: String? = "The computer closed the connection."
                do {
                    while let frame = try await control.next() {
                        guard let message = try? Wire.decode(HostMessage.self, from: frame) else { continue }
                        note(message)
                        if case .refused(let why) = message { reason = why }
                        continuation.yield(.message(message))
                    }
                } catch {
                    reason = "The connection was lost."
                }
                finish(reason)
            },
            Task { [self] in
                do {
                    while let data = try await video.next() {
                        continuation.yield(.frame(try VideoFrame(decoding: data)))
                    }
                } catch {}
                // A refusal arrives on the control stream; let it speak first.
                try? await Task.sleep(for: .seconds(1))
                finish("The video stream ended.")
            },
        ]
        let closed = state.withLock { state in
            state.tasks = tasks
            return state.closed
        }
        if closed { tasks.forEach { $0.cancel() } }
    }

    private func finish(_ reason: String?) {
        let old = state.withLock { state -> State? in
            guard !state.closed else { return nil }
            state.closed = true
            defer { state.tasks = [] }
            return state
        }
        guard let old else { return }
        outbox.finish()
        old.control?.close()
        old.video?.close()
        old.tasks.forEach { $0.cancel() }
        continuation.yield(.ended(reason))
        continuation.finish()
    }
}
