import CSkybert
import Foundation
import SkybertKit

/// Captures one display and encodes the pictures the pump admits, on a thread of its own.
final class ScreenCapture: VideoSource, @unchecked Sendable {
    private struct Shared {
        var capture: OpaquePointer?
        var resend = false
        var stopped = false
        var started: CheckedContinuation<Void, Error>?
        var ended: [CheckedContinuation<Void, Never>] = []
        var running = false
    }

    private let display: DisplayInfo
    private let codec: VideoCodec
    private let settings: VideoSettings
    private let pump: VideoPump
    private let onFailure: @Sendable (String) -> Void
    private let shared = Locked(Shared())

    init(
        display: DisplayInfo, codec: VideoCodec, settings: VideoSettings, pump: VideoPump,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.display = display
        self.codec = codec
        self.settings = settings
        self.pump = pump
        self.onFailure = onFailure
    }

    /// Returns once the first picture is there and an encoder takes it, so that a failure leads to
    /// the client's next codec.
    func start() async throws {
        try await withCheckedThrowingContinuation { continuation in
            shared.withLock {
                $0.started = continuation
                $0.running = true
            }
            let thread = Thread { self.run() }
            thread.name = "skybert.capture"
            thread.qualityOfService = .userInteractive
            thread.start()
        }
    }

    func windowOpened() { wake() }
    func refresh() { wake { $0.resend = true } }

    func stop() async {
        wake { $0.stopped = true }
        await withCheckedContinuation { done in
            let running = shared.withLock { state in
                if state.running { state.ended.append(done) }
                return state.running
            }
            if !running { done.resume() }
        }
    }

    private func wake(_ change: (inout Shared) -> Void = { _ in }) {
        shared.withLock {
            change(&$0)
            if let capture = $0.capture { sky_capture_wake(capture) }
        }
    }

    private var stopped: Bool { shared.withLock { $0.stopped } }

    /// The first outcome answers `start`; false if that has happened already.
    @discardableResult
    private func answer(_ result: Result<Void, Error>) -> Bool {
        let continuation = shared.withLock { state in
            defer { state.started = nil }
            return state.started
        }
        continuation?.resume(with: result)
        return continuation != nil
    }

    // MARK: On the thread

    private func run() {
        let inhibitor = IdleInhibitor()
        var failures = 0
        while !stopped {
            do {
                try capture { failures = 0 }
            } catch {
                if answer(.failure(error)) { break }
                // Happens on mode changes; try again for a while.
                failures += 1
                if failures == 10 {
                    onFailure("Screen capture stopped: \(error.localizedDescription)")
                    break
                }
                for _ in 0..<10 where !stopped { Thread.sleep(forTimeInterval: 0.1) }
            }
        }
        answer(.failure(CancellationError()))
        inhibitor.release()
        let ended = shared.withLock { state in
            state.running = false
            defer { state.ended = [] }
            return state.ended
        }
        ended.forEach { $0.resume() }
    }

    /// Returns when stopped.
    private func capture(working: () -> Void) throws {
        let socket = try WaylandSession.socket()
        let capture = try withError { sky_capture_open(socket, display.name, Int32(settings.maxFPS), $0) }
        shared.withLock { $0.capture = capture }
        defer {
            shared.withLock { $0.capture = nil }
            sky_capture_close(capture)
        }
        var encoder: Encoder?
        var latest: sky_picture?
        /// Whether the client has yet to get `latest`.
        var pending = false
        // The next picture is captured beside the latest, which stays intact until it is replaced.
        while !stopped {
            var picture = sky_picture()
            switch sky_capture_next(capture, &picture) {
            case SKY_CAPTURE_PICTURE:
                latest = picture
                pending = true
                if encoder?.fits(picture) != true {
                    encoder = try Encoder(picture, display: display, codec: codec, settings: settings)
                    // It knows nothing of what the client has seen.
                    pump.requestKeyframe()
                    answer(.success(()))
                }
                working()
            case SKY_CAPTURE_WOKEN: break
            default: throw LinuxError("the compositor ended it")
            }
            let resend = shared.withLock { state in
                defer { state.resend = false }
                return state.resend
            }
            if resend { pending = true }
            guard pending, let latest, let encoder, let admission = pump.admit() else { continue }
            pending = false
            pump.finish(
                admission, captureTime: latest.time,
                encoder.encode(latest, keyframe: admission.keyframe, bitrate: admission.bitrate))
        }
    }
}

/// libavcodec's output as SkybertKit wants it.
final class Encoder {
    private let encoder: OpaquePointer
    private let codec: VideoCodec
    private let input: (width: Int32, height: Int32, format: Int32)

    var name: String { String(cString: sky_encoder_name(encoder)) }

    init(_ picture: sky_picture, display: DisplayInfo, codec: VideoCodec, settings: VideoSettings) throws {
        self.codec = codec
        input = (picture.width, picture.height, picture.format)
        let full = settings.retina || display.scale <= 1
        // 4:2:0 video needs even sides.
        let width = (full ? picture.width : Int32(display.width)) & ~1
        let height = (full ? picture.height : Int32(display.height)) & ~1
        var picture = picture
        encoder = try withError {
            sky_encoder_open(codec == .hevc, &picture, width, height, Int32(settings.maxFPS), 8_000_000, $0)
        }
    }

    deinit { sky_encoder_close(encoder) }

    func fits(_ picture: sky_picture) -> Bool {
        input == (picture.width, picture.height, picture.format)
    }

    func encode(_ picture: sky_picture, keyframe: Bool, bitrate: Int) -> EncodedPicture? {
        var picture = picture
        var data: UnsafePointer<UInt8>?
        var size = 0
        var isKeyframe = false
        guard sky_encoder_encode(encoder, &picture, keyframe, Int32(clamping: bitrate), &data, &size, &isKeyframe),
              let data
        else { return nil }
        return EncodedPicture(
            annexB: UnsafeBufferPointer(start: data, count: size), codec: codec, isKeyframe: isKeyframe)
    }
}

/// Keeps the computer from sleeping or locking while someone is watching.
private final class IdleInhibitor {
    private let process = Process()

    init() {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/systemd-inhibit")
        // `cat` ends with us, whatever happens, because its input does.
        process.arguments = ["--what=idle:sleep", "--who=Skybert", "--why=Someone is connected", "cat"]
        process.standardInput = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    func release() { (process.standardInput as? Pipe).map { try? $0.fileHandleForWriting.close() } }
}
