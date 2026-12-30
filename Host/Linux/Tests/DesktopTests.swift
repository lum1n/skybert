import Foundation
import Testing

@testable import SkybertKit
@testable import SkybertLinux

/// A client controlling a real desktop. It types and clicks, so it only runs where
/// SKYBERT_TEST_DESKTOP says that is fine: scripts/check-linux-desktop.sh starts a compositor for it.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SKYBERT_TEST_DESKTOP"] == "1"))
struct DesktopTests {
    /// One at a time in SKYBERT_TEST_CODEC, to test them next to each other on desktops of their own.
    static let codecs = ProcessInfo.processInfo.environment["SKYBERT_TEST_CODEC"].flatMap(VideoCodec.init)
        .map { [$0] } ?? [.hevc, .h264]

    struct TimedOut: Error { let what: String }

    func eventually(_ what: String, _ seconds: Double = 5, _ condition: () throws -> Bool) async throws {
        let deadline = MonotonicClock.now + seconds
        while !(try condition()) {
            guard MonotonicClock.now < deadline else { throw TimedOut(what: what) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    final class Client: Sendable {
        let session: ClientSession
        let messages = Locked<[HostMessage]>([])
        let frames = Locked<[VideoFrame]>([])
        let delays = Locked<[Double]>([])

        init(socket: String, hello: ClientHello) {
            session = ClientSession(hello: hello) { service in
                let stream = try UnixSocket.connect(to: socket)
                try await stream.write(Data([service == .control ? 0 : 1]))
                return stream
            }
            Task { [session, messages, frames, delays] in
                for await event in session.events {
                    switch event {
                    case .message(let message): messages.withLock { $0.append(message) }
                    case .frame(let frame):
                        if let delay = session.displayed(frame) { delays.withLock { $0.append(delay) } }
                        frames.withLock { $0.append(frame) }
                    case .ended: break
                    }
                }
            }
        }

        func find<T>(_ match: (HostMessage) -> T?) -> T? { messages.withLock { $0.lazy.compactMap(match).last } }
        var displays: [DisplayInfo] {
            find { if case .welcome(let welcome) = $0 { welcome.displays } else { nil } } ?? []
        }

        func key(_ usage: UInt16, with modifier: KeyMap.Modifier) {
            let held = KeyMap.usage(for: modifier)
            for (usage, down) in [(held, true), (usage, true), (usage, false), (held, false)] {
                session.send(.input(.key(usage: usage, down: down)))
            }
        }
    }

    @discardableResult
    func run(_ command: String, input: String? = nil) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        if let input {
            let pipe = Pipe()
            process.standardInput = pipe
            try process.run()
            try pipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try pipe.fileHandleForWriting.close()
        } else {
            try process.run()
        }
        return process
    }

    /// The frames as a file ffmpeg reads.
    func annexB(_ frames: [VideoFrame]) -> Data {
        var out = Data()
        for frame in frames {
            for set in frame.parameterSets { out += [0, 0, 0, 1] + set }
            var rest = frame.data[...]
            while rest.count > 4 {
                let length = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                out += [0, 0, 0, 1] + rest.dropFirst(4).prefix(length)
                rest = rest.dropFirst(4 + length)
            }
        }
        return out
    }

    @Test(.timeLimit(.minutes(1)), arguments: codecs)
    func controlsTheDesktop(codec: VideoCodec) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("skybert-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let received = directory.appendingPathComponent("received")

        // Records keys and mouse reports, and keeps changing so that there is something to film.
        let script = """
            stty raw -echo; printf '\\033[?1003h\\033[?1006h'
            (i=0; while :; do i=$((i+1)); printf '\\033[2;2H%d  ' $i; sleep 0.01; done) &
            exec cat >'\(received.path)'
            """
        let window = Process()
        window.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        window.arguments = ["kitty", "--config", "NONE", "-o", "confirm_os_window_close=0", "-o", "background=#204060", "sh", "-c", script]
        try window.run()
        defer { window.terminate() }
        try await eventually("the terminal opens") { FileManager.default.fileExists(atPath: received.path) }
        try await Task.sleep(for: .seconds(1))

        let server = HostServer(backend: LinuxBackend())
        let serving = Locked<[Task<Void, Never>]>([])
        let socket = directory.appendingPathComponent("s").path
        let listener = try UnixListener(path: socket, mode: 0o600) { stream in
            let task = Task {
                guard let kind = try? await stream.read(max: 1)?.first else { return }
                await server.serve(stream, service: Service.allCases[Int(kind)], peer: "ipad")
            }
            serving.withLock { $0.append(task) }
        }
        let client = Client(socket: socket, hello: ClientHello(screenWidth: 1, screenHeight: 1, codecs: [codec]))
        let result: Result<Void, Error>
        do {
            try await client.session.start()
            try await use(client, window: window, received: received, directory: directory, codec: codec)
            result = .success(())
        } catch {
            result = .failure(error)
        }
        // The GPU's libraries don't take it well if the process ends while they are encoding.
        client.session.close()
        listener.close()
        for task in serving.withLock({ $0 }) { await task.value }
        try result.get()
    }

    private func use(
        _ client: Client, window: Process, received: URL, directory: URL, codec: VideoCodec
    ) async throws {
        func terminal() -> String { (try? String(decoding: Data(contentsOf: received), as: UTF8.self)) ?? "" }

        // Video.
        try await eventually("video arrives") { client.frames.withLock { $0.count } > 60 }
        let display = try #require(client.displays.first)
        #expect(client.frames.withLock { $0[0].isKeyframe && $0.dropFirst().allSatisfy { !$0.isKeyframe } })
        let began = client.frames.withLock { $0.count }
        try await Task.sleep(for: .seconds(2))
        let rate = client.frames.withLock { $0.count - began } / 2
        let delays = client.delays.withLock { $0.sorted() }
        print("\(codec): \(rate) fps, capture to client: median \(delays[delays.count / 2] * 1000) ms")
        #expect(rate > 40)

        // Pointer: the terminal reports buttons and scrolling with the cell they happened in.
        client.session.send(.input(.pointer(x: display.width / 2, y: display.height / 2)))
        client.session.send(.input(.button(.left, down: true, clicks: 1)))
        client.session.send(.input(.button(.left, down: false, clicks: 1)))
        try await eventually("a click arrives") { terminal().contains(/\e\[<0;\d+;\d+M\e\[<0;\d+;\d+m/) }
        client.session.send(.input(.button(.right, down: true, clicks: 1)))
        client.session.send(.input(.button(.right, down: false, clicks: 1)))
        try await eventually("a right click arrives") { terminal().contains(/\e\[<2;\d+;\d+M/) }
        // Content moving down is scrolling up, button 64.
        client.session.send(.input(.scroll(dx: 0, dy: 100)))
        try await eventually("scrolling arrives") { terminal().contains(/\e\[<64;\d+;\d+M/) }
        #expect(!terminal().contains(/\e\[<65;/))
        try await eventually("the pointer's shape arrives") {
            client.find { if case .cursorShape(let shape) = $0 { shape } else { nil } } != nil
        }

        // Keyboard: on the layout, beyond it, and with modifiers.
        let text = "Hei på deg, {x: ~1€}! Привет 你好 😀 ok"
        client.session.send(.input(.text(text)))
        try await eventually("text arrives") { terminal().contains(text) }
        client.key(0x04, with: .shift)
        client.key(0x05, with: .control)
        try await eventually("keys arrive") { terminal().hasSuffix("A\u{02}") }

        // An agent, through its tools: 1920×1080 pixels, 1280×720 points, 1568×882 in the screenshot.
        let agent = AgentTools(client: AgentClient(status: { throw TimedOut(what: "status") }) { _ in
            let stream = try UnixSocket.connect(to: directory.appendingPathComponent("s").path)
            try await stream.write(Data([2]))
            return stream
        })
        func picture(_ content: [JSON], _ name: String) throws -> String {
            let data = try #require(content.last?["data"]?.string.flatMap { Data(base64Encoded: $0) })
            let keep = ProcessInfo.processInfo.environment["SKYBERT_TEST_PICTURES"] ?? directory.path
            try data.write(to: URL(fileURLWithPath: "\(keep)/\(codec.rawValue)-\(name).png"))
            // Width and height from the PNG's header.
            func number(_ at: Int) -> Int { data[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
            return "\(number(16))×\(number(20))"
        }
        let asked = MonotonicClock.now
        let full = try await agent.call("screenshot", ["computer": "desk"])
        print("\(codec): a screenshot takes \((MonotonicClock.now - asked) * 1000) ms")
        #expect(try picture(full, "screenshot") == "1568×882")
        let pixel = directory.appendingPathComponent("pixel")
        let shot = directory.appendingPathComponent("shot")
        try #require(full.last?["data"]?.string.flatMap { Data(base64Encoded: $0) }).write(to: shot)
        try run("ffmpeg -v error -f image2pipe -i '\(shot.path)' -vf format=rgb24,crop=1:1:784:600 -f rawvideo '\(pixel.path)'").waitUntilExit()
        #expect(try Data(contentsOf: pixel) == Data([0x20, 0x40, 0x60]))
        #expect(full.first?["text"]?.string?.contains("1568×882") == true)
        let zoomed = try await agent.call(
            "screenshot", ["computer": "desk", "region": ["x": 0, "y": 0, "width": 392, "height": 196]])
        #expect(try picture(zoomed, "zoomed") == "480×240")
        // The same place as the click above, which reported the same cell.
        let clicks = terminal().matches(of: /\e\[<0;(\d+);(\d+)M/).map { "\($0.1),\($0.2)" }
        _ = try await agent.call("click", ["computer": "desk", "x": 784, "y": 441])
        try await eventually("the agent's click arrives") {
            let now = terminal().matches(of: /\e\[<0;(\d+);(\d+)M/).map { "\($0.1),\($0.2)" }
            return now == clicks + [clicks[0]]
        }
        _ = try await agent.call("scroll", ["computer": "desk", "x": 784, "y": 441, "dy": 100])
        try await eventually("the agent scrolls down") { terminal().contains(/\e\[<65;\d+;\d+M/) }
        _ = try await agent.call("type_text", ["computer": "desk", "text": "agent på jobb"])
        _ = try await agent.call("press_key", ["computer": "desk", "keys": "ctrl+b"])
        try await eventually("the agent types") { terminal().hasSuffix("agent på jobb\u{02}") }

        // Clipboard, both ways.
        client.session.send(.clipboard("from the iPad"))
        try await Task.sleep(for: .milliseconds(500))
        let pasted = directory.appendingPathComponent("pasted")
        try run("wl-paste -n >'\(pasted.path)'").waitUntilExit()
        #expect(try String(contentsOf: pasted, encoding: .utf8) == "from the iPad")
        func copied() -> [String] {
            client.messages.withLock { $0.compactMap { if case .clipboard(let text) = $0 { text } else { nil } } }
        }
        #expect(copied().isEmpty)
        // It stays behind to serve pastes, and Foundation would wait for that.
        try run("wl-copy", input: "from the desktop")
        try await eventually("a copy arrives") { copied() == ["from the desktop"] }

        // A lost picture comes again as a keyframe.
        window.terminate()
        try await Task.sleep(for: .seconds(1))
        let still = client.frames.withLock { $0.count }
        client.session.send(.needsKeyframe)
        try await eventually("a keyframe arrives") {
            client.frames.withLock { $0.dropFirst(still).contains { $0.isKeyframe } }
        }

        // Everything decodes.
        let video = directory.appendingPathComponent("video")
        let all = client.frames.withLock { $0 }
        try annexB(all).write(to: video)
        let format = codec == .hevc ? "hevc" : "h264"
        let keep = ProcessInfo.processInfo.environment["SKYBERT_TEST_PICTURES"] ?? directory.path
        let ffmpeg = try run("""
            cd '\(keep)' && ffmpeg -v error -xerror -y -f \(format) -i '\(video.path)' -frames:v 60 -update 1 \
            '\(codec.rawValue).png' && ffmpeg -v error -xerror -f \(format) -i '\(video.path)' -f null -
            """)
        ffmpeg.waitUntilExit()
        #expect(ffmpeg.terminationStatus == 0)
    }
}
