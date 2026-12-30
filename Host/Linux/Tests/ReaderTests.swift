import Foundation
import Testing

@testable import SkybertKit
@testable import SkybertLinux

/// An agent using apps without seeing them, on a desktop and session bus that scripts/check-linux-desktop.sh
/// starts for it.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SKYBERT_TEST_READER"] == "1"))
struct ReaderTests {
    struct TimedOut: Error { let what: String }

    let directory: URL
    let tools: AgentTools

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("skybert-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let server = HostServer(backend: LinuxBackend())
        let socket = directory.appendingPathComponent("s").path
        let listener = try UnixListener(path: socket, mode: 0o600) { stream in
            Task { await server.serve(stream, service: .agent, peer: "laptop") }
        }
        tools = AgentTools(client: AgentClient(status: { throw TimedOut(what: "status") }) { _ in
            _ = listener
            return try UnixSocket.connect(to: socket)
        })
    }

    func call(_ tool: String, _ arguments: [String: JSON] = [:]) async throws -> String {
        let content = try await tools.call(tool, .object(arguments.merging(["computer": "desk"]) { $1 }))
        return content.compactMap { $0["text"]?.string }.joined(separator: "\n")
    }

    /// Reads until `text` is there.
    func read(until text: String, seconds: Double = 20) async throws -> String {
        let deadline = MonotonicClock.now + seconds
        var last = ""
        while MonotonicClock.now < deadline {
            last = try await call("read_screen")
            if last.contains(text) { return last }
            try await Task.sleep(for: .milliseconds(200))
        }
        print(last)
        throw TimedOut(what: text)
    }

    func element(_ what: String, in screen: String) throws -> JSON {
        let line = try #require(screen.split(separator: "\n").first { $0.contains("] \(what)") }, "\(what) in \(screen)")
        return .int(try #require(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" })))
    }

    func start(_ command: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    @Test(.timeLimit(.minutes(1))) func fillsInAWebPage() async throws {
        let page = directory.appendingPathComponent("page.html")
        try Data("""
            <!doctype html><meta charset=utf-8><title>Order form</title><h1>Order</h1><p>Two <b>brown</b> boxes.</p>
            <label>Name <input id=n value="Vegard"></label> <label>Code <input type=password value="hunter2"></label>
            <label><input type=checkbox id=g> Gift</label> <button disabled>Later</button>
            <button onclick="document.title = 'Sent ' + n.value + ' ' + g.checked">Send</button>
            <p style="margin-top:9000px">Far below</p>
            """.utf8).write(to: page)
        let profile = directory.appendingPathComponent("profile")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data("user_pref('datareporting.policy.dataSubmissionEnabled', false);".utf8)
            .write(to: profile.appendingPathComponent("user.js"))
        let chromium = ProcessInfo.processInfo.environment["SKYBERT_TEST_CHROMIUM"]
        let browser = try start(chromium.map {
            [$0, "--user-data-dir=\(profile.path)", "--no-first-run", "--ozone-platform=wayland", "--force-renderer-accessibility", page.absoluteString]
        } ?? ["firefox", "--no-remote", "--profile", profile.path, page.absoluteString])
        defer { browser.terminate() }

        _ = try await read(until: "\"Gift\"")
        let began = MonotonicClock.now
        let screen = try await call("read_screen")
        print("browser: read in \((MonotonicClock.now - began) * 1000) ms\n\(screen)")
        #expect(screen.contains("heading \"Order\"") && screen.contains("Two brown boxes."))
        #expect(screen.contains("entry \"Name\" = \"Vegard\""))
        #expect(screen.contains("password text \"Code\" (content hidden"))
        #expect(!screen.contains("•") && !screen.contains("●") && !screen.contains("hunter2"))

        #expect(try await call("read_screen", ["find": "gift"]).split(separator: "\n").count < 6)
        await #expect(throws: DialError.self) {
            try await call("press_element", ["element": element("button \"Later\"", in: screen)])
        }
        _ = try await call("set_text", ["element": element("entry \"Name\"", in: screen), "text": "Åse \"B\" 你好"])
        _ = try await call("press_element", ["element": element("check box \"Gift\"", in: screen)])
        let after = try await call("press_element", ["element": element("button \"Send\"", in: screen), "read": true])
        #expect(after.contains("Window") && after.contains("(checked"), "\(after)")
        _ = try await read(until: "Sent Åse \\\"B\\\" 你好 true")

        // Chromium only takes text from the keyboard, which another window has now.
        guard chromium != nil else { return }
        let typed = directory.appendingPathComponent("typed")
        let terminal = try start([
            "kitty", "--config", "NONE", "-o", "confirm_os_window_close=0", "--title", "Shell", "sh", "-c",
            "stty raw -echo; exec cat >'\(typed.path)'",
        ])
        defer { terminal.terminate() }
        _ = try await read(until: "The window in front, \"Shell (kitty)\"")
        await #expect(throws: DialError.self) {
            try await call("set_text", ["element": element("entry \"Name\"", in: screen), "text": "stray"])
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(try Data(contentsOf: typed).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func fillsInADialog() async throws {
        let output = directory.appendingPathComponent("output")
        let dialog = try start([
            "sh", "-c", "zenity --forms --title Address --text Where --add-entry=Street --add-password=Pin >'\(output.path)'",
        ])
        defer { dialog.terminate() }
        let screen = try await read(until: "Street")
        print("zenity:\n\(screen)")
        _ = try await call("set_text", ["element": element("text box \"Street\"", in: screen), "text": "Storgata 1"])
        _ = try await call("set_text", ["element": element("text box \"Pin\"", in: screen), "text": "hunter2"])
        // GTK doesn't say that this is a password.
        let filled = try await read(until: "Storgata 1")
        #expect(filled.contains("text box \"Pin\" (content hidden") && !filled.contains("hunter2"), "\(filled)")

        // An app that tells nothing comes in front, and leaves again.
        let terminal = try start(["kitty", "--config", "NONE", "-o", "confirm_os_window_close=0", "--title", "Shell", "sleep", "60"])
        defer { terminal.terminate() }
        let behind = try await read(until: "The window in front, \"Shell (kitty)\", can't be read.")
        #expect(behind.contains("Other windows that can be read:"))
        let pin = try element("text box \"Pin\"", in: filled)
        // GTK takes text without the keyboard.
        _ = try await call("set_text", ["element": pin, "text": "hunter3"])
        let number = try #require(behind.firstMatch(of: /\[(\d+)\] "Address" of zenity/)?.1)
        _ = try await call("press_element", ["element": .int(Int(number)!)])
        _ = try await read(until: "Window [\(number)] \"Address\"")
        _ = try await call("press_element", ["element": element("button \"OK\"", in: screen)])
        dialog.waitUntilExit()
        #expect(try String(contentsOf: output, encoding: .utf8).hasPrefix("Storgata 1|hunter3"))
        await #expect(throws: DialError.self) { try await call("press_element", ["element": element("button \"OK\"", in: screen)]) }
    }
}
