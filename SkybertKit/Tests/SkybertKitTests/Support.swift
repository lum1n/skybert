import Foundation
@testable import SkybertKit

/// One end of an in-memory stream.
final class MemoryStream: ByteStream, @unchecked Sendable {
    private let input: Pipe
    private let output: Pipe

    static func pair() -> (MemoryStream, MemoryStream) {
        let a = Pipe(), b = Pipe()
        return (MemoryStream(input: a, output: b), MemoryStream(input: b, output: a))
    }

    private init(input: Pipe, output: Pipe) {
        self.input = input
        self.output = output
    }

    func read(max: Int) async throws -> Data? { await input.read(max: max) }
    func write(_ data: Data) async throws { try await output.write(data) }
    func close() {
        Task { [input, output] in
            await input.close()
            await output.close()
        }
    }

    actor Pipe {
        private var data = Data()
        private var closed = false
        private var reader: CheckedContinuation<Void, Never>?

        func read(max: Int) async -> Data? {
            while data.isEmpty {
                if closed { return nil }
                await withCheckedContinuation { reader = $0 }
            }
            let part = Data(data.prefix(max))
            data = Data(data.dropFirst(part.count))
            return part
        }

        func write(_ more: Data) throws {
            if closed { throw FramingError.truncated }
            data.append(more)
            wake()
        }

        func close() {
            closed = true
            wake()
        }

        private func wake() {
            reader?.resume()
            reader = nil
        }
    }
}

/// A Mac whose screen is a counter: every 5 ms a new "picture", encoded as its number.
final class FakeMac: HostBackend, Sendable {
    let name: String
    let kind: SessionState
    let inputs = Locked<[InputEvent]>([])
    let clipboard = Locked<String?>(nil)
    let display = DisplayInfo(id: 1, name: "Built-in", width: 1440, height: 900, scale: 2)
    let second = DisplayInfo(id: 2, name: "External", width: 1920, height: 1080, scale: 1)

    let codecs: [VideoCodec]

    init(name: String, kind: SessionState, codecs: [VideoCodec] = [.hevc, .h264]) {
        self.codecs = codecs
        self.name = name
        self.kind = kind
    }

    func state() async -> SessionState { kind }
    func displays() async throws -> [DisplayInfo] { [display, second] }
    func input(_ event: InputEvent, display: UInt32) { inputs.withLock { $0.append(event) } }
    func setClipboard(_ text: String) { clipboard.withLock { $0 = text } }
    func readScreen(window: Int?, find: String?) async throws -> ScreenText {
        ScreenText(windows: [], window: nil, elements: [], isCut: false)
    }
    func act(_ action: ElementAction, on element: Int) async throws {
        inputs.withLock { $0.append(.text("\(action) \(element)")) }
    }
    func screenshot(of display: DisplayInfo, region: ScreenRegion?, maxSide: Int) async throws -> Screenshot {
        guard let layout = ScreenshotLayout(
            display: display, pixelWidth: Int(display.width * display.scale),
            pixelHeight: Int(display.height * display.scale), region: region, maxSide: maxSide)
        else { throw TimedOut() }
        return Screenshot(png: Data(name.utf8), width: layout.outputWidth, height: layout.outputHeight)
    }
    func events() -> AsyncStream<HostEvent> {
        AsyncStream { $0.yield(.cursor(display: 1, x: 10, y: 20)) }
    }

    func makeVideo(display: DisplayInfo, codec: VideoCodec, settings: VideoSettings, pump: VideoPump)
        async throws -> any VideoSource
    {
        guard codecs.contains(codec) else { throw TimedOut() }
        return Source(pump: pump, text: name)
    }

    final class Source: VideoSource {
        let pump: VideoPump
        let text: String
        let task = Locked<Task<Void, Never>?>(nil)

        init(pump: VideoPump, text: String) {
            self.pump = pump
            self.text = text
        }

        func start() async throws {
            task.withLock {
                $0 = Task { [pump, text] in
                    while !Task.isCancelled {
                        if let admission = pump.admit() {
                            pump.finish(admission, captureTime: MonotonicClock.now, EncodedPicture(
                                isKeyframe: admission.keyframe,
                                parameterSets: admission.keyframe ? [Data([1]), Data([2, 3])] : [],
                                data: Data(text.utf8)))
                        }
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                }
            }
        }

        func windowOpened() {}
        func refresh() {}
        func stop() async { task.withLock { $0 }?.cancel() }
    }
}

struct TimedOut: Error {}

func eventually(_ seconds: Double = 5, _ condition: @Sendable () async -> Bool) async throws {
    let deadline = MonotonicClock.now + seconds
    while !(await condition()) {
        guard MonotonicClock.now < deadline else { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// Consumes a session's events, acking frames as the app does.
final class Watcher: Sendable {
    struct Seen {
        var messages: [HostMessage] = []
        var frames: [VideoFrame] = []
        var ended: String??
    }
    let seen = Locked(Seen())

    init(_ session: ClientSession) {
        Task { [seen] in
            for await event in session.events {
                switch event {
                case .message(let message): seen.withLock { $0.messages.append(message) }
                case .frame(let frame):
                    session.displayed(frame)
                    seen.withLock { $0.frames.append(frame) }
                case .ended(let why): seen.withLock { $0.ended = .some(why) }
                }
            }
        }
    }

    var messages: [HostMessage] { seen.withLock { $0.messages } }
    var frames: [VideoFrame] { seen.withLock { $0.frames } }
    var ended: String?? { seen.withLock { $0.ended } }
    var welcomes: [Welcome] {
        messages.compactMap { if case .welcome(let welcome) = $0 { welcome } else { nil } }
    }
}
