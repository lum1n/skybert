import Foundation
import Testing
@testable import SkybertKit

private func connect(to server: HostServer, peer: String = "ipad", hello: ClientHello = .test) -> ClientSession {
    ClientSession(hello: hello) { service in
        let (client, host) = MemoryStream.pair()
        Task { await server.serve(host, service: service, peer: peer) }
        return client
    }
}

extension ClientHello {
    static var test: ClientHello { ClientHello(screenWidth: 100, screenHeight: 100) }
}

@Suite struct SessionTests {
    @Test func videoInputAndClipboard() async throws {
        let mac = FakeMac(name: "desk", kind: .user(name: "vegard"))
        let session = connect(to: HostServer(backend: mac))
        let watcher = Watcher(session)
        try await session.start()
        try await eventually { watcher.frames.count > 20 }
        #expect(watcher.welcomes == [Welcome(state: .user(name: "vegard"), displays: [mac.display, mac.second], activeDisplay: 1)])
        let frames = watcher.frames
        #expect(frames[0].isKeyframe && frames[0].parameterSets.count == 2)
        #expect(frames.map(\.sequence) == Array(0..<UInt32(frames.count)))

        let typed: [InputEvent] = (0..<200).map { .key(usage: UInt16($0), down: $0 % 2 == 0) }
        for event in typed { session.send(.input(event)) }
        session.send(.clipboard("hei"))
        try await eventually { mac.clipboard.withLock { $0 } == "hei" }
        #expect(mac.inputs.withLock { $0 } == typed)
        try await eventually { session.roundTrip != nil }
        session.close()
        try await eventually { watcher.ended != nil }
    }

    @Test func letsGoOfKeysWhenTheClientDisappears() async throws {
        let mac = FakeMac(name: "desk", kind: .loginWindow)
        let session = connect(to: HostServer(backend: mac))
        let watcher = Watcher(session)
        try await session.start()
        session.send(.input(.key(usage: 0xE3, down: true)))
        try await eventually { mac.inputs.withLock { $0.count } == 1 }
        session.close()
        try await eventually { mac.inputs.withLock { $0.last } == .key(usage: 0xE3, down: false) }
        _ = watcher
    }

    @Test func switchingDisplayRestartsVideo() async throws {
        let mac = FakeMac(name: "desk", kind: .loginWindow)
        let session = connect(to: HostServer(backend: mac))
        let watcher = Watcher(session)
        try await session.start()
        try await eventually { watcher.frames.count > 3 }
        session.send(.selectDisplay(99))  // ignored
        session.send(.selectDisplay(2))
        try await eventually { watcher.frames.last?.display == 2 }
        let first = try #require(watcher.frames.first { $0.display == 2 })
        #expect(first.isKeyframe && first.sequence == 0)
        #expect(watcher.messages.contains(.displays([mac.display, mac.second], active: 2)))
        session.close()
    }

    @Test func fallsBackToH264AndReportsWhenNothingWorks() async throws {
        let old = connect(to: HostServer(backend: FakeMac(name: "old", kind: .loginWindow, codecs: [.h264])))
        let none = connect(to: HostServer(backend: FakeMac(name: "none", kind: .loginWindow, codecs: [])))
        let oldWatcher = Watcher(old), noneWatcher = Watcher(none)
        try await old.start()
        try await none.start()
        try await eventually { oldWatcher.frames.count > 3 }
        #expect(oldWatcher.frames[0].codec == .h264)
        try await eventually {
            noneWatcher.messages.contains { if case .problem = $0 { true } else { false } }
        }
        #expect(noneWatcher.ended == nil)
        old.close()
        none.close()
    }

    @Test func refusesAnotherProtocolVersion() async throws {
        var hello = ClientHello.test
        hello.version = 0
        let session = connect(to: HostServer(backend: FakeMac(name: "x", kind: .loginWindow)), hello: hello)
        let watcher = Watcher(session)
        try await session.start()
        try await eventually { watcher.ended != nil }
        #expect(watcher.ended == .some("Update the app on this device to connect."))
    }

    @Test func anotherDeviceCannotTakeTheVideoOfASession() async throws {
        let server = HostServer(backend: FakeMac(name: "desk", kind: .loginWindow))
        let hello = ClientHello.test
        let session = connect(to: server, hello: hello)
        let watcher = Watcher(session)
        try await session.start()
        try await eventually { watcher.frames.count > 3 }
        let (thief, host) = MemoryStream.pair()
        Task { await server.serve(host, service: .video, peer: "other") }
        let frames = FrameStream(thief, limit: 1 << 20)
        try await frames.write(Wire.encode(VideoHello(session: hello.session)))
        #expect(try await frames.next() == nil)
        session.close()
    }

    @Test func aMessageTooLargeToSendDoesNotEndTheSession() async throws {
        let mac = FakeMac(name: "desk", kind: .user(name: "vegard"))
        let session = connect(to: HostServer(backend: mac))
        let watcher = Watcher(session)
        try await session.start()
        session.send(.clipboard(String(repeating: "x", count: FrameStream.controlLimit)))
        session.send(.clipboard("hei"))
        try await eventually { mac.clipboard.withLock { $0 } == "hei" }
        #expect(watcher.ended == nil)
        session.close()
    }

    @Test func hostSkipsMessagesTooLargeToSend() async throws {
        let (client, host) = MemoryStream.pair()
        let outbox = Outbox(FrameStream(host, limit: FrameStream.controlLimit))
        // Control characters take six bytes each in JSON.
        outbox.send(.clipboard(String(repeating: "\u{1}", count: 1 << 20)))
        outbox.send(.clipboard("hei"))
        let frame = try #require(try await FrameStream(client, limit: FrameStream.controlLimit).next())
        #expect(try Wire.decode(HostMessage.self, from: frame) == .clipboard("hei"))
    }

    @Test func notesASilentHost() async throws {
        let session = ClientSession(hello: .test) { _ in MemoryStream.pair().0 }
        let watcher = Watcher(session)
        try await session.start()
        try await eventually(10) { watcher.ended != nil }
        #expect(watcher.ended == .some("The computer stopped answering."))
    }
}

/// The daemon's registry and router over real Unix sockets.
@Suite(.serialized) struct DaemonTests {
    final class Daemon: Sendable {
        let router = HostRouter()
        let registry: AgentRegistry
        let listener: UnixListener
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("sky-\(UInt32.random(in: 0...(.max))).sock").path

        /// `user` stands in for the socket's credentials: tests can't run agents as other users.
        init(user: @escaping @Sendable () -> UInt32) throws {
            let registry = AgentRegistry(router: router, access: .init(isAdmin: { $0 == 501 })) { request in
                request == .invite ? .invite("wired1") : .failed("no")
            }
            self.registry = registry
            listener = try UnixListener(path: path, mode: 0o666) { socket in
                let user = user()
                Task { await registry.serve(socket, user: user) }
            }
        }
        deinit { listener.close(); unlink(path) }

        func connect(peer: String = "ipad") -> (ClientSession, Watcher) {
            let session = ClientSession(hello: .test) { [router] service in
                let (client, host) = MemoryStream.pair()
                Task { await router.serve(host, service: service, peer: peer) }
                return client
            }
            return (session, Watcher(session))
        }
    }

    @Test func clientFollowsTheScreenThroughLoginAndLogout() async throws {
        let user = Locked<UInt32>(0)
        let daemon = try Daemon { user.withLock { $0 } }
        let login = FakeMac(name: "login", kind: .loginWindow)
        let loginAgent = AgentLink(path: daemon.path, kind: .loginWindow, backend: login) { Permissions(screenRecording: true, accessibility: true) }
        let loginTask = Task { try await loginAgent.run() }
        try await eventually { await daemon.registry.activeSession?.kind == .loginWindow }

        let (session, watcher) = daemon.connect()
        try await session.start()
        try await eventually { watcher.frames.last?.data == Data("login".utf8) }
        session.send(.input(.text("password")))
        try await eventually { login.inputs.withLock { $0 } == [.text("password")] }

        // Log in: another agent, another user, then the console changes hands.
        user.withLock { $0 = 501 }
        let desk = FakeMac(name: "desk", kind: .user(name: "vegard"))
        let deskAgent = AgentLink(path: daemon.path, kind: .user, backend: desk) { Permissions(screenRecording: true, accessibility: true) }
        let deskTask = Task { try await deskAgent.run() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await daemon.registry.activeSession?.kind == .loginWindow)
        await daemon.registry.setConsoleUser(501)
        try await eventually { watcher.frames.last?.data == Data("desk".utf8) }
        #expect(try #require(watcher.frames.first { $0.data == Data("desk".utf8) }).isKeyframe)
        #expect(watcher.welcomes.map(\.state) == [.loginWindow, .user(name: "vegard")])
        #expect(watcher.messages.contains(.state(.switching)))
        session.send(.input(.text("hello")))
        try await eventually { desk.inputs.withLock { $0 } == [.text("hello")] }
        #expect(login.inputs.withLock { $0 } == [.text("password")])

        // Log out.
        user.withLock { $0 = 0 }
        await daemon.registry.setConsoleUser(0)
        try await eventually { watcher.frames.last?.data == Data("login".utf8) }
        #expect(watcher.ended == nil)
        #expect(await daemon.router.connected == ["ipad"])

        session.close()
        try await eventually { await daemon.router.connected.isEmpty }
        loginTask.cancel()
        deskTask.cancel()
    }

    @Test func clientWaitsWhileNoAgentRuns() async throws {
        let daemon = try Daemon { 0 }
        let (session, watcher) = daemon.connect()
        try await session.start()
        try await Task.sleep(for: .milliseconds(200))
        #expect(watcher.welcomes.isEmpty && watcher.ended == nil)
        // Told so, or the client would take the silence for a lost connection.
        #expect(watcher.messages == [.state(.switching)])
        let mac = FakeMac(name: "login", kind: .loginWindow)
        let task = Task { try await AgentLink(path: daemon.path, kind: .loginWindow, backend: mac) { Permissions(screenRecording: false, accessibility: false) }.run() }
        try await eventually { watcher.frames.count > 3 }
        session.close()
        task.cancel()
    }

    @Test func removedDevicesAreCutOff() async throws {
        let daemon = try Daemon { 0 }
        let mac = FakeMac(name: "login", kind: .loginWindow)
        let task = Task { try await AgentLink(path: daemon.path, kind: .loginWindow, backend: mac) { Permissions(screenRecording: true, accessibility: true) }.run() }
        let (kept, keptWatcher) = daemon.connect(peer: "ipad")
        let (gone, goneWatcher) = daemon.connect(peer: "phone")
        try await kept.start()
        try await gone.start()
        try await eventually { keptWatcher.frames.count > 3 && goneWatcher.frames.count > 3 }
        await daemon.router.keepOnly(peers: ["ipad"])
        try await eventually { goneWatcher.ended != nil }
        let count = keptWatcher.frames.count
        try await eventually { keptWatcher.frames.count > count + 5 }
        kept.close()
        task.cancel()
    }

    @Test func agentsReachTheSessionOnScreen() async throws {
        let daemon = try Daemon { 501 }
        let rights = Locked(AgentRight.all)
        let client = AgentClient(status: { throw TimedOut() }) { [router = daemon.router] _ in
            let (near, far) = MemoryStream.pair()
            Task { await router.serve(far, service: .agent, peer: "laptop", rights: rights.withLock { $0 }) }
            return near
        }
        await #expect(throws: DialError("Nobody is logged in on that computer, or Skybert isn't running in their session.")) {
            try await client.request(.displays, on: "desk")
        }
        let mac = FakeMac(name: "desk", kind: .user(name: "vegard"))
        let task = Task { try await AgentLink(path: daemon.path, kind: .user, backend: mac) { Permissions(screenRecording: true, accessibility: true) }.run() }
        await daemon.registry.setConsoleUser(501)
        try await eventually { await daemon.registry.activeSession?.kind == .user }
        #expect(try await client.request(.displays, on: "desk") == .displays([mac.display, mac.second]))
        // An agent isn't someone watching.
        #expect(await daemon.router.connected.isEmpty)
        #expect(await daemon.router.agentsActive == ["laptop"])

        // Each right on its own. Nothing of a request is done if part of it isn't allowed.
        let point = AgentStep.input(.pointer(x: 1, y: 1)), text = AgentStep.input(.text("x"))
        let shift = AgentStep.input(.key(usage: 0xE1, down: true))
        let requests: [(AgentRequest, Set<AgentRight>)] = [
            (.displays, []), (.screenshot(display: nil, region: nil, maxSide: 100), [.see]),
            (.perform([point, .pause(0), .input(.button(.left, down: true, clicks: 1))], display: 1), [.click]),
            (.perform([.input(.scroll(dx: 0, dy: 1))], display: 1), [.click]), (.perform([text], display: 1), [.type]),
            (.perform([point, shift], display: 1), [.click, .type]),
            (.read(window: nil, find: nil), [.read]), (.act(.press, on: 1), [.click]), (.act(.setText(""), on: 1), [.type]),
        ]
        for given in [[], [.see], [.read], [.click], [.type], [.see, .click], AgentRight.all] as [Set<AgentRight>] {
            rights.withLock { $0 = given }
            for (request, needed) in requests {
                mac.inputs.withLock { $0 = [] }
                let worked = (try? await client.request(request, on: "desk")) != nil
                #expect(worked == needed.isSubset(of: given), "\(request) with \(given)")
                if !worked { #expect(mac.inputs.withLock { $0 }.isEmpty) }
            }
        }
        rights.withLock { $0 = [.see] }
        await #expect(throws: DialError(
            "The user hasn't allowed this. Agents on “laptop” may: see. This also takes: type.")
        ) { try await client.request(.perform([text], display: 1), on: "desk") }
        rights.withLock { $0 = AgentRight.all }
        mac.inputs.withLock { $0 = [] }

        // Taking a permission back stops what is under way, and viewers' doesn't count.
        let long = [AgentStep.input(.key(usage: 0xE3, down: true))] + Array(repeating: .pause(1), count: 60) + [.input(.text("late"))]
        let call = Task { try await client.request(.perform(long, display: 1), on: "desk") }
        try await eventually { mac.inputs.withLock { $0.count } == 1 }
        await daemon.router.keepOnly(peers: ["laptop"], agents: ["laptop": [.see, .click]])
        await #expect(throws: DialError.self) { try await call.value }
        try await eventually { mac.inputs.withLock { $0 } == [.key(usage: 0xE3, down: true), .key(usage: 0xE3, down: false)] }
        task.cancel()
    }

    @Test func onlyRootMayClaimTheLoginWindow() async throws {
        let daemon = try Daemon { 501 }
        let stream = try UnixSocket.connect(to: daemon.path)
        let frames = FrameStream(stream, limit: 1 << 20)
        try await frames.write(Wire.encode(LocalHello.agent(.loginWindow, Permissions(screenRecording: true, accessibility: true))))
        #expect(try await frames.next() == nil)
        #expect(await daemon.registry.activeSession == nil)
    }

    @Test func onlyAdministratorsManage() async throws {
        let user = Locked<UInt32>(501)
        let daemon = try Daemon { user.withLock { $0 } }
        #expect(try await AdminClient(path: daemon.path).request(.invite) == .invite("wired1"))
        user.withLock { $0 = 502 }
        guard case .failed = try await AdminClient(path: daemon.path).request(.invite) else {
            Issue.record("a standard user got the invite")
            return
        }
    }

    @Test func socketsReportTheirPeer() async throws {
        let seen = Locked<UInt32?>(nil)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("sky-peer-\(UInt32.random(in: 0...(.max)))").path
        let listener = try UnixListener(path: path, mode: 0o600) { socket in seen.withLock { $0 = try? socket.peerUserID() } }
        let socket = try UnixSocket.connect(to: path)
        try await eventually { seen.withLock { $0 } != nil }
        #expect(seen.withLock { $0 } == getuid())
        socket.close()
        listener.close()
        unlink(path)
    }
}
