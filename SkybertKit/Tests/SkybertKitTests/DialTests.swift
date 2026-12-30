import Foundation
import Testing

@testable import SkybertKit

/// An app viewing another computer through the daemon's socket.
@Suite struct DialTests {
    private func daemon(
        admin: Bool = true, _ dial: @escaping AgentRegistry.Dial
    ) throws -> (DaemonDialer, UnixListener) {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("sky-\(UUID().uuidString.prefix(8))").path
        let registry = AgentRegistry(router: HostRouter(), access: .init { _ in admin }, dial: dial) { _ in .failed("") }
        let listener = try UnixListener(path: path, mode: 0o600) { socket in
            Task { await registry.serve(socket, user: 501) }
        }
        return (DaemonDialer(path: path), listener)
    }

    @Test func aWholeSessionGoesThrough() async throws {
        let mac = FakeMac(name: "desk", kind: .user(name: "vegard"))
        let server = HostServer(backend: mac)
        let (dialer, listener) = try daemon { service, computer in
            #expect(computer == "desk")
            let (near, far) = MemoryStream.pair()
            Task { await server.serve(far, service: service, peer: "laptop") }
            return near
        }
        defer { listener.close() }
        let session = ClientSession(hello: ClientHello(screenWidth: 1, screenHeight: 1)) {
            try await dialer.dial($0, on: "desk")
        }
        let watcher = Watcher(session)
        try await session.start()
        try await eventually { watcher.frames.count > 50 && watcher.welcomes.count == 1 }
        session.send(.input(.text("hi")))
        try await eventually { mac.inputs.withLock { $0 } == [.text("hi")] }
        session.close()
        try await eventually { watcher.ended != nil }
    }

    @Test func eitherEndClosesTheOther() async throws {
        let (near, far) = MemoryStream.pair()
        let (dialer, listener) = try daemon { _, _ in near }
        defer { listener.close() }
        let first = try await dialer.dial(.control, on: "desk")
        try await far.write(Data([1, 2]))
        #expect(try await first.read(max: 10) == Data([1, 2]))
        first.close()
        #expect(try await far.read(max: 10) == nil)

        let (near2, far2) = MemoryStream.pair()
        let (dialer2, listener2) = try daemon { _, _ in near2 }
        defer { listener2.close() }
        let second = try await dialer2.dial(.control, on: "desk")
        far2.close()
        #expect(try await second.read(max: 10) == nil)
    }

    @Test func saysWhyItFails() async throws {
        let (dialer, listener) = try daemon { _, _ in throw DialError("no route") }
        defer { listener.close() }
        await #expect(throws: DialError("no route")) { try await dialer.dial(.control, on: "desk") }

        let (user, listener2) = try daemon(admin: false) { _, _ in
            Issue.record("dialed for someone who may not")
            throw DialError("")
        }
        defer { listener2.close() }
        await #expect(throws: DialError("Only an administrator of this computer can view others.")) {
            try await user.dial(.control, on: "desk")
        }
        await #expect(throws: DialError("The Skybert service isn't running on this computer.")) {
            try await DaemonDialer(path: "/nonexistent").dial(.control, on: "desk")
        }
    }

    @Test func aRefusalSaysWhatToDo() {
        let refused = DialError("dial control@desk: Denied: laptop may not use \"control\" on desk")
        #expect(DialError.explain(refused, computer: "desk", deviceName: "laptop")
            == "Allow “laptop” in Skybert on desk.")
        #expect(DialError.explain(DialError("no route"), computer: "desk", deviceName: "laptop") == "no route")
        #expect(DialError.explain(refused, computer: "desk", deviceName: "laptop", service: .agent)
            .hasPrefix("Allow agents on “laptop” in Skybert on desk."))
        #expect(DialError.explain(DialError("NoSuchService: no service"), computer: "desk", deviceName: "laptop", service: .agent)
            .contains("update"))
    }
}
