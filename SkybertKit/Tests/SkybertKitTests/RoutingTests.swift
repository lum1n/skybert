import Foundation
import Testing
@testable import SkybertKit

private let granted = Permissions(screenRecording: true, accessibility: true)

/// The registry with agents played by hand, so each side's user and timing can be chosen.
@Suite struct RegistryTests {
    private let router = HostRouter()
    private let registry: AgentRegistry

    init() {
        registry = AgentRegistry(router: router, access: .init(isAdmin: { _ in true })) { _ in .invite("wired1") }
    }

    /// Connects to the registry as `user` and says hello.
    private func connect(_ hello: LocalHello, user: UInt32) async throws -> FrameStream {
        let (near, far) = MemoryStream.pair()
        Task { [registry] in await registry.serve(far, user: user) }
        let frames = FrameStream(near, limit: 1 << 20)
        try await frames.write(Wire.encode(hello))
        return frames
    }

    private func command(_ agent: FrameStream) async throws -> AgentCommand {
        try Wire.decode(AgentCommand.self, from: try #require(try await agent.next()))
    }

    @Test func anotherUserCannotTakeAChannel() async throws {
        let agent = try await connect(.agent(.loginWindow, granted), user: 0)
        try await eventually { await registry.activeSession != nil }
        let (client, host) = MemoryStream.pair()
        Task { [router] in await router.serve(host, service: .control, peer: "ipad") }
        let device = FrameStream(client, limit: 1 << 20)
        try await device.write(Data("hello".utf8))
        guard case .open(let id, .control, peer: "ipad") = try await command(agent) else {
            Issue.record("expected a request for a control channel")
            return
        }

        let thief = try await connect(.channel(id), user: 501)
        #expect(try await thief.next() == nil)
        let channel = try await connect(.channel(id), user: 0)
        #expect(try await channel.next() == Data("hello".utf8))
        // Used up: the same id doesn't open a second channel.
        let again = try await connect(.channel(id), user: 0)
        #expect(try await again.next() == nil)
        client.close()
    }

    @Test func theNewestAgentOfAUserReplacesTheOld() async throws {
        let old = try await connect(.agent(.loginWindow, Permissions(screenRecording: false, accessibility: false)), user: 0)
        try await eventually { await registry.activeSession != nil }
        let new = try await connect(.agent(.loginWindow, granted), user: 0)
        #expect(try await old.next() == nil)
        try await eventually { await registry.activeSession?.permissions == granted }
        await registry.requestPermissions()
        #expect(try await command(new) == .requestPermissions)
        new.close()
        try await eventually { await registry.activeSession == nil }
    }

    @Test func permissionReportsUpdateTheSession() async throws {
        let agent = try await connect(.agent(.loginWindow, Permissions(screenRecording: false, accessibility: true)), user: 0)
        try await eventually { await registry.activeSession?.permissions.all == false }
        try await agent.write(Data("not a report".utf8))  // skipped
        try await agent.write(Wire.encode(AgentReport.permissions(granted)))
        try await eventually { await registry.activeSession?.permissions == granted }
        agent.close()
    }

    @Test func unknownAdminRequestsAreAnswered() async throws {
        let app = try await connect(.admin, user: 501)
        try await app.write(Data(#"{"fromTheFuture":{}}"#.utf8))
        guard case .failed = try Wire.decode(AdminResponse.self, from: try #require(try await app.next())) else {
            Issue.record("expected a failure")
            return
        }
        try await app.write(Wire.encode(AdminRequest.invite))
        #expect(try Wire.decode(AdminResponse.self, from: try #require(try await app.next())) == .invite("wired1"))
        app.close()
    }

    @Test func theFirstFrameIsReadWithoutTouchingTheNext() async throws {
        let (a, b) = MemoryStream.pair()
        try await a.write(FrameStream.encode(Data([1, 2])) + Data([9, 8]))
        #expect(try await AgentRegistry.readFrame(b, limit: 2) == Data([1, 2]))
        #expect(try await b.read(max: 10) == Data([9, 8]))
        try await a.write(Data([0, 0, 0, 3]))
        await #expect(throws: FramingError.tooLarge(3)) { try await AgentRegistry.readFrame(b, limit: 2) }
    }
}

@Suite struct RouterTests {
    /// A client of `router` that has sent its hello.
    private func client(of router: HostRouter) async throws -> FrameStream {
        let (near, far) = MemoryStream.pair()
        Task { await router.serve(far, service: .control, peer: "ipad") }
        let frames = FrameStream(near, limit: 1 << 20)
        try await frames.write(Data("hello".utf8))
        return frames
    }

    @Test func triesAgainWhenAnAgentCannotBeReached() async throws {
        let router = HostRouter()
        let attempts = Locked(0)
        let (agent, channel) = MemoryStream.pair()
        await router.activate { _, _ in
            let attempt = attempts.withLock { $0 += 1; return $0 }
            guard attempt > 1 else { throw TimedOut() }
            return channel
        }
        let device = try await client(of: router)
        let frames = FrameStream(agent, limit: 1 << 20)
        #expect(try await frames.next() == Data("hello".utf8))
        try await frames.write(Data("welcome".utf8))
        #expect(try await device.next() == Data("welcome".utf8))
        #expect(attempts.withLock { $0 } == 2)
        device.close()
    }

    @Test func theClientIsClosedWhenItsAgentEndsTheStream() async throws {
        let router = HostRouter()
        let (agent, channel) = MemoryStream.pair()
        await router.activate { _, _ in channel }
        let device = try await client(of: router)
        let frames = FrameStream(agent, limit: 1 << 20)
        #expect(try await frames.next() == Data("hello".utf8))
        try await frames.write(Data("refused".utf8))
        frames.close()
        #expect(try await device.next() == Data("refused".utf8))
        #expect(try await device.next() == nil)
        try await eventually { await router.connected.isEmpty }
    }
}

@Suite struct SocketTests {
    private let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("sky-\(UInt32.random(in: 0...(.max))).sock").path

    @Test func replacesAStaleSocketAndCarriesLargeWrites() async throws {
        try Data("left behind".utf8).write(to: URL(fileURLWithPath: path))
        defer { unlink(path) }
        let accepted = Locked<UnixSocket?>(nil)
        let listener = try UnixListener(path: path, mode: 0o600) { socket in accepted.withLock { $0 = socket } }
        defer { listener.close() }
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)

        let socket = try UnixSocket.connect(to: path)
        try await eventually { accepted.withLock { $0 } != nil }
        let far = try #require(accepted.withLock { $0 })
        // Far more than the kernel buffers, so the write has to be continued.
        let big = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        async let sent: Void = FrameStream(socket, limit: 1 << 22).write(big)
        #expect(try await FrameStream(far, limit: 1 << 22).next() == big)
        try await sent
        socket.close()
        #expect(try await far.read(max: 1) == nil)
    }

    @Test func reportsBadPaths() {
        #expect(throws: SocketError.self) { try UnixSocket.connect(to: path) }
        let long = "/tmp/" + String(repeating: "a", count: 200)
        #expect { try UnixSocket.connect(to: long) } throws: { ($0 as? SocketError)?.code == ENAMETOOLONG }
        #expect { try UnixListener(path: long, mode: 0o600) { _ in } } throws: { ($0 as? SocketError)?.code == ENAMETOOLONG }
    }
}
