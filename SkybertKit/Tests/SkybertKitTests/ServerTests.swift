import Foundation
import Testing

@testable import SkybertKit

/// Plays exe.dev: answers by the first word or two of each command, and remembers them all.
private final class FakeExe: ExeRunner {
    let commands = Locked<[String]>([])
    let answer: @Sendable (String, Int) -> CommandResult

    init(_ answer: @escaping @Sendable (String, Int) -> CommandResult) { self.answer = answer }

    func run(_ command: String) async throws -> CommandResult {
        let count = commands.withLock { $0.append(command); return $0.count }
        return answer(command, count)
    }

    var verbs: [String] { commands.withLock { $0 }.map { $0.split(separator: " ").prefix($0.hasPrefix("share") ? 2 : 1).joined(separator: " ") } }
}

private let installed = CommandResult(output: "skybert: started\nskybert-invite: wired1abc\n")

@Suite struct ExeDevTests {
    private func setUp(_ exe: FakeExe, reachable: Bool = true) async throws -> String {
        try await ExeDev(runner: exe, isReachable: { _ in reachable }, pause: {}).setUp { _ in }
    }

    @Test func createsAServer() async throws {
        let exe = FakeExe { command, _ in
            command.hasPrefix("ls") ? CommandResult(output: #"{"vms":[{"vm_name":"my-blog"},{"vm_name":"skybert-notes"}]}"#)
                : command.hasPrefix("ssh") ? installed : CommandResult(output: "{}")
        }
        #expect(try await setUp(exe) == "wired1abc")
        #expect(exe.verbs == ["ls", "new", "ssh", "share port", "share set-public"])
        let name = try #require(exe.commands.withLock { $0 }[3].split(separator: " ").dropFirst(2).first)
        #expect(ExeDev.isServerName(String(name)))
        #expect(exe.commands.withLock { $0 }[1].contains("--name=\(name) "))
    }

    /// A second Mac, or another try after a failure.
    @Test func reusesTheServer() async throws {
        let exe = FakeExe { command, _ in
            command.hasPrefix("ls") ? CommandResult(output: #"{"vms":[{"vm_name":"skybert-abcd2345","status":"running"}]}"#)
                : command.hasPrefix("ssh") ? installed : CommandResult(output: "")
        }
        #expect(try await setUp(exe) == "wired1abc")
        #expect(exe.verbs == ["ls", "ssh", "share port", "share set-public"])
    }

    @Test func waitsForTheServerToStart() async throws {
        let exe = FakeExe { command, count in
            command.hasPrefix("ls") ? CommandResult(output: "{}")
                : command.hasPrefix("ssh") ? (count < 6 ? CommandResult(output: "", errors: "no route", code: 255) : installed)
                : CommandResult(output: "")
        }
        #expect(try await setUp(exe) == "wired1abc")
        #expect(exe.verbs.filter { $0 == "ssh" }.count == 4)
    }

    @Test func aFailedScriptIsNotRepeated() async throws {
        let exe = FakeExe { command, _ in
            command.hasPrefix("ls") ? CommandResult(output: #"{"vms":[{"vm_name":"skybert-abcd2345"}]}"#)
                : CommandResult(output: "skybert: started\n", errors: "Couldn't download wired.\n", code: 1)
        }
        await #expect(throws: ServerSetupError("Couldn't set up the server skybert-abcd2345: Couldn't download wired.")) {
            try await setUp(exe)
        }
        #expect(exe.verbs == ["ls", "ssh"])
    }

    @Test func saysWhatExeDevSays() async throws {
        let exe = FakeExe { command, _ in
            command.hasPrefix("ls") ? CommandResult(output: "{}")
                : CommandResult(output: "", errors: #"{"error":"Choose a plan to start creating VMs."}"#, code: 422)
        }
        await #expect(throws: ServerSetupError("exe.dev: Choose a plan to start creating VMs.")) { try await setUp(exe) }
    }

    @Test func anUnreachableServerIsAnError() async throws {
        let exe = FakeExe { command, _ in
            command.hasPrefix("ls") ? CommandResult(output: "{}") : installed
        }
        await #expect(throws: ServerSetupError.self) { try await setUp(exe, reachable: false) }
    }

    @Test func errorsNeverShowTheInvite() {
        #expect(!ExeDev.reason(CommandResult(output: "skybert-invite: wired1secret", code: 1)).contains("wired1"))
    }

    @Test func readsReplies() throws {
        let body = Data("{\"stdout\":\"aGVs\"}\n\n{\"stdout\":\"bG8K\"}\n{\"stderr\":\"b29wcwo=\"}\n{\"exit_code\":3}\n".utf8)
        #expect(try ExeHTTPSRunner.result(status: 200, isStream: true, body: body) == CommandResult(output: "hello\n", errors: "oops\n", code: 3))
        #expect(try ExeHTTPSRunner.result(status: 200, isStream: true, body: Data("{\"stdout\":\"aGVs\"}\n".utf8)).code != 0)
        #expect(try ExeHTTPSRunner.result(status: 200, isStream: false, body: Data(#"{"vms":[]}"#.utf8)) == CommandResult(output: #"{"vms":[]}"#))
        #expect(try ExeHTTPSRunner.result(status: 422, isStream: false, body: Data("x".utf8)).code == 422)
        #expect(throws: ServerSetupError.self) { try ExeHTTPSRunner.result(status: 401, isStream: false, body: Data()) }
    }

    @Test func findsTheKey() {
        #expect(ExeDev.key(in: " exe1.AbC_d-9\n") == "exe1.AbC_d-9")
        #expect(ExeDev.key(in: "EXE_TOKEN=\"exe0.aaaa.bbbb\"") == "exe0.aaaa.bbbb")
        #expect(ExeDev.key(in: "ssh-ed25519 AAAA") == nil)
    }

    /// scripts/check-server.sh runs the real script.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SKYBERT_SERVER_SCRIPT"] != nil))
    func writesTheScript() throws {
        let path = ProcessInfo.processInfo.environment["SKYBERT_SERVER_SCRIPT"]!
        try ServerScript.text(name: "skybert-abcd2345", relayURL: "http://127.0.0.1:\(ServerScript.relayPort)")
            .write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// Creates a real server, which stays. SKYBERT_LIVE names a directory with an exe.dev key in `key`;
    /// the invite is written next to it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SKYBERT_LIVE"] != nil))
    func setsUpARealServer() async throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SKYBERT_LIVE"]!)
        let key = try #require(ExeDev.key(in: String(contentsOf: directory.appendingPathComponent("key"), encoding: .utf8)))
        let clock = ContinuousClock(), start = clock.now
        let invite = try await ExeDev(runner: ExeHTTPSRunner(key: key)).setUp { print("live: \($0) at \(clock.now - start)") }
        print("live: done at \(clock.now - start)")
        try invite.write(to: directory.appendingPathComponent("invite"), atomically: true, encoding: .utf8)
    }
}
