import Foundation
import SkybertDaemon
import SkybertKit
import Testing
import Wired
import WiredBridge

/// The daemon, an agent with a fake screen, and clients, over a real wired network on this machine.
@Suite(.serialized) struct EndToEndTests {
    final class Screen: HostBackend {
        let typed = Locked<[InputEvent]>([])
        let kind: SessionState
        init(kind: SessionState = .loginWindow) { self.kind = kind }
        func state() async -> SessionState { kind }
        func screenshot(of display: DisplayInfo, region: ScreenRegion?, maxSide: Int) async throws -> Screenshot {
            // About as large as real ones, and larger than a control message may be.
            Screenshot(png: Data(count: 5_000_000), width: 800, height: 600)
        }
        func displays() async throws -> [DisplayInfo] {
            [DisplayInfo(id: 1, name: "Fake", width: 800, height: 600, scale: 1)]
        }
        func input(_ event: InputEvent, display: UInt32) { typed.withLock { $0.append(event) } }
        func setClipboard(_ text: String) {}
        func events() -> AsyncStream<HostEvent> { AsyncStream { _ in } }
        func makeVideo(display: DisplayInfo, codec: VideoCodec, settings: VideoSettings, pump: VideoPump)
            async throws -> any VideoSource { Source(pump: pump) }
    }

    /// 60 frames a second of 20 kB, about 10 Mbit/s.
    final class Source: VideoSource {
        let pump: VideoPump
        let task = Locked<Task<Void, Never>?>(nil)
        init(pump: VideoPump) { self.pump = pump }
        func start() async throws {
            task.withLock { $0 = Task { [pump] in
                while !Task.isCancelled {
                    if let admission = pump.admit() {
                        pump.finish(admission, captureTime: MonotonicClock.now, EncodedPicture(
                            isKeyframe: admission.keyframe, parameterSets: [], data: Data(count: 20_000)))
                    }
                    try? await Task.sleep(for: .milliseconds(16))
                }
            } }
        }
        func windowOpened() {}
        func refresh() {}
        func stop() async { task.withLock { $0 }?.cancel() }
    }

    final class Seen: Sendable {
        let frames = Locked(0)
        let delays = Locked<[Double]>([])
        let ended = Locked(false)
        init(_ session: ClientSession) {
            Task { [frames, delays, ended] in
                for await event in session.events {
                    switch event {
                    case .frame(let frame):
                        let delay = session.displayed(frame)
                        frames.withLock { $0 += 1 }
                        if let delay { delays.withLock { $0.append(delay) } }
                    case .ended: ended.withLock { $0 = true }
                    case .message: break
                    }
                }
            }
        }
    }

    struct TimedOut: Error { let what: String }

    func eventually(_ what: String, _ seconds: Double = 15, _ condition: () async throws -> Bool) async throws {
        let deadline = MonotonicClock.now + seconds
        while !(try await condition()) {
            guard MonotonicClock.now < deadline else { throw TimedOut(what: what) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func session(_ node: WiredNode) -> (ClientSession, Seen) {
        let session = ClientSession(hello: ClientHello(screenWidth: 1, screenHeight: 1)) {
            try await node.open($0, on: "mac")
        }
        return (session, Seen(session))
    }

    @Test(.timeLimit(.minutes(2))) func approvedDevicesConnectAndOthersDoNot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("skybert-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let vps = try await anchor(options: AnchorOptions(
            name: "vps", bindHost: "127.0.0.1", port: 0, qadPort: 0, publicHost: "127.0.0.1", ephemeral: true))
        let ipad = try await join(options: JoinOptions(name: "ipad", invite: vps.invite(), ephemeral: true))

        // This user stands in for root at the login window.
        let socket = directory.appendingPathComponent("s").path
        let access = AgentRegistry.Access { _ in true }
        var core = try DaemonCore(directory: directory, access: access) { print("daemon: \($0)") }
        var listener = try UnixListener(path: socket, mode: 0o600) { [core] stream in
            Task { await core.serve(stream, user: 0) }
        }
        let screen = Screen()
        let agent = Task {
            while !Task.isCancelled {
                try? await AgentLink(path: socket, kind: .loginWindow, backend: screen) {
                    Permissions(screenRecording: true, accessibility: true)
                }.run()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        let admin = AdminClient(path: socket)
        func status() async throws -> HostStatus {
            guard case .status(let status) = try await admin.request(.status) else { throw TimedOut(what: "status") }
            return status
        }

        guard case .failed = try await admin.request(.join(name: "Not Valid", invite: "wired1x")) else {
            Issue.record("accepted an invalid name")
            return
        }
        _ = try await admin.request(.join(name: "mac", invite: " \(vps.invite())\n"))
        try await eventually("the Mac joins") { try await status().network == .joined }
        try await eventually("the agent registers") { try await status().session == .loginWindow }
        #expect(try await status().members.map { [$0.name, "\($0.isAnchor)"] } == [["ipad", "false"], ["vps", "true"]])

        // Nobody is allowed until the user says so.
        await #expect(throws: (any Error).self) { try await ipad.open(.control, on: "mac") }

        _ = try await admin.request(.setAllowed(["ipad"]))
        await #expect(throws: (any Error).self) { try await vps.open(.control, on: "mac") }
        let (first, seen) = session(ipad)
        try await first.start()
        try await eventually("video arrives") { seen.frames.withLock { $0 } > 120 }
        let delays = seen.delays.withLock { $0.sorted() }
        print("capture to ack-send over wired: median \(delays[delays.count / 2] * 1000) ms, worst \(delays.last! * 1000) ms")
        #expect(delays[delays.count / 2] < 0.05)
        #expect(ipad.path(node: "mac") == .direct)
        first.send(.input(.text("hunter2")))
        try await eventually("input arrives") { screen.typed.withLock { $0 } == [.text("hunter2")] }
        #expect(try await status().connected == ["ipad"])

        // Taking the approval back ends the session and keeps the device out.
        _ = try await admin.request(.setAllowed([]))
        try await eventually("the session drops") { seen.ended.withLock { $0 } }
        await #expect(throws: (any Error).self) { try await ipad.open(.control, on: "mac") }
        _ = try await admin.request(.setAllowed(["ipad"]))

        // A restarted daemon joins by itself and keeps its identity.
        let id = vps.members().first { $0.name == "mac" }?.id
        listener.close()
        await core.stop()
        core = try DaemonCore(directory: directory, access: access) { print("daemon: \($0)") }
        listener = try UnixListener(path: socket, mode: 0o600) { [core] stream in
            Task { await core.serve(stream, user: 0) }
        }
        await core.start()
        try await eventually("the Mac joins again") { try await status().network == .joined }
        #expect(vps.members().first { $0.name == "mac" }?.id == id)
        let (second, seenAgain) = session(ipad)
        try await eventually("the client reconnects") { (try? await second.start()) != nil }
        try await eventually("video arrives again") { seenAgain.frames.withLock { $0 } > 30 }

        // Revoking the device on the anchor cuts a live session.
        _ = try vps.revoke(name: "ipad")
        try await eventually("the revoked device drops") { seenAgain.ended.withLock { $0 } }
        await #expect(throws: (any Error).self) { try await ipad.open(.control, on: "mac") }

        agent.cancel()
        listener.close()
        await core.stop()
        await ipad.close()
        await vps.close()
    }

    /// One computer viewing another, both with nothing but their daemons in the network.
    @Test(.timeLimit(.minutes(1))) func aComputerViewsAnotherThroughItsDaemon() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("skybert-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let vps = try await anchor(options: AnchorOptions(
            name: "vps", bindHost: "127.0.0.1", port: 0, qadPort: 0, publicHost: "127.0.0.1", ephemeral: true))

        func start(_ name: String) async throws -> (core: DaemonCore, listener: UnixListener, socket: String) {
            let home = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let socket = home.appendingPathComponent("s").path
            let core = try DaemonCore(directory: home, access: .init { _ in true }) { print("\(name): \($0)") }
            let listener = try UnixListener(path: socket, mode: 0o600) { stream in
                Task { await core.serve(stream, user: 0) }
            }
            _ = try await AdminClient(path: socket).request(.join(name: name, invite: vps.invite()))
            return (core, listener, socket)
        }
        let desk = try await start("desk"), laptop = try await start("laptop")
        let screen = Screen()
        let agent = Task {
            try await AgentLink(path: desk.socket, kind: .loginWindow, backend: screen) {
                Permissions(screenRecording: true, accessibility: true)
            }.run()
        }
        func status(_ socket: String) async throws -> HostStatus? {
            guard case .status(let status) = try await AdminClient(path: socket).request(.status) else { return nil }
            return status
        }
        try await eventually("the laptop sees the desk") {
            try await status(laptop.socket)?.members.contains { $0.name == "desk" } == true
        }
        let dialer = DaemonDialer(path: laptop.socket)
        await #expect(throws: DialError("That is this computer.")) { try await dialer.dial(.control, on: "laptop") }
        do {
            _ = try await dialer.dial(.control, on: "desk")
            Issue.record("the desk let in a computer nobody approved")
        } catch {
            print("not approved: \(error.localizedDescription)")
        }

        _ = try await AdminClient(path: desk.socket).request(.setAllowed(["laptop"]))
        let session = ClientSession(hello: ClientHello(screenWidth: 1, screenHeight: 1)) {
            try await dialer.dial($0, on: "desk")
        }
        let seen = Seen(session)
        try await session.start()
        try await eventually("video arrives") { seen.frames.withLock { $0 } > 120 }
        let delays = seen.delays.withLock { $0.sorted() }
        print("capture to ack-send through the daemon: median \(delays[delays.count / 2] * 1000) ms")
        session.send(.input(.text("hello")))
        try await eventually("input arrives") { screen.typed.withLock { $0 } == [.text("hello")] }
        #expect(try await status(laptop.socket)?.members.first { $0.name == "desk" }?.isDirect == true)

        // Viewing doesn't let agents in, and the other way round.
        let client = AgentClient(path: laptop.socket)
        #expect(try await client.computers().map(\.name) == ["desk"])
        do {
            _ = try await client.request(.displays, on: "desk")
            Issue.record("the desk let in an agent nobody approved")
        } catch {
            #expect(error.localizedDescription.hasPrefix("Allow agents on “laptop” in Skybert on desk."), "\(error)")
        }
        _ = try await AdminClient(path: desk.socket).request(.setAgents(["laptop": AgentRight.all]))
        // The screen above is a login window, which is not for agents.
        await #expect(throws: DialError("Nobody is logged in on that computer.")) {
            try await client.request(.displays, on: "desk")
        }
        let user = Screen(kind: .user(name: "vegard"))
        let userAgent = Task {
            try await AgentLink(path: desk.socket, kind: .loginWindow, backend: user) {
                Permissions(screenRecording: true, accessibility: true)
            }.run()
        }
        try await eventually("the user's session takes over") {
            (try? await client.request(.displays, on: "desk")) == .displays(try await user.displays())
        }
        let start = MonotonicClock.now
        guard case .screenshot(let picture, _, _) = try await client.request(.screenshot(display: nil, region: nil, maxSide: 1568), on: "desk")
        else { throw TimedOut(what: "screenshot") }
        print("a 5 MB screenshot through the daemons: \((MonotonicClock.now - start) * 1000) ms")
        #expect(picture.png.count == 5_000_000)
        #expect(try await client.request(.perform([.input(.text("agent"))], display: 1), on: "desk") == .done)
        #expect(user.typed.withLock { $0 } == [.text("agent")])
        #expect(try await status(desk.socket)?.agentsActive == ["laptop"])
        _ = try await AdminClient(path: desk.socket).request(.setAgents(["laptop": [.see], "phone": []]))
        #expect(try await status(desk.socket)?.agentRights == ["laptop": [.see]])
        await #expect(throws: DialError.self) {
            try await client.request(.perform([.input(.text("no"))], display: 1), on: "desk")
        }
        #expect(user.typed.withLock { $0 } == [.text("agent")])
        _ = try await AdminClient(path: desk.socket).request(.setAllowed([]))
        try await eventually("the session ends") { seen.ended.withLock { $0 } }
        await #expect(throws: (any Error).self) { try await dialer.dial(.control, on: "desk") }
        #expect(try await client.request(.displays, on: "desk") == .displays(try await user.displays()))
        _ = try await AdminClient(path: desk.socket).request(.setAgents([:]))
        await #expect(throws: DialError.self) { try await client.request(.displays, on: "desk") }
        userAgent.cancel()

        // Leaving the network takes a session along.
        _ = try await AdminClient(path: desk.socket).request(.setAllowed(["laptop"]))
        let another = ClientSession(hello: ClientHello(screenWidth: 1, screenHeight: 1)) {
            try await dialer.dial($0, on: "desk")
        }
        let seenAnother = Seen(another)
        try await another.start()
        _ = try await AdminClient(path: laptop.socket).request(.leave)
        try await eventually("the session ends") { seenAnother.ended.withLock { $0 } }

        agent.cancel()
        for daemon in [desk, laptop] {
            daemon.listener.close()
            await daemon.core.stop()
        }
        await vps.close()
    }

    /// A Mac app that views by itself, then has the service installed, then uninstalled.
    @Test(.timeLimit(.minutes(1))) func theServiceTakesTheAppsPlaceAndGivesItBack() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("skybert-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let vps = try await anchor(options: AnchorOptions(
            name: "vps", bindHost: "127.0.0.1", port: 0, qadPort: 0, publicHost: "127.0.0.1", ephemeral: true))
        let invite = vps.invite()
        func registered() -> String? { vps.members().first { $0.name == "laptop" }?.id }

        let own = directory.appendingPathComponent("app")
        let app = try await join(options: JoinOptions(name: "laptop", invite: invite, stateDir: own.path))
        let id = registered()
        #expect(id != nil)
        await app.close()
        let key = try #require(NodeIdentity.loadKey(for: "laptop", in: own))

        // Without the key, the network takes the service for someone else.
        do {
            let other = directory.appendingPathComponent("other").path
            _ = try await join(options: JoinOptions(name: "laptop", invite: invite, stateDir: other))
            Issue.record("another key got the name")
        } catch {
            #expect(error.localizedDescription.contains("belongs to another key"), "\(error.localizedDescription)")
        }

        let home = directory.appendingPathComponent("daemon")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let socket = home.appendingPathComponent("s").path
        let core = try DaemonCore(directory: home, access: .init { _ in true }) { print("laptop: \($0)") }
        let listener = try UnixListener(path: socket, mode: 0o600) { stream in Task { await core.serve(stream, user: 0) } }
        let admin = AdminClient(path: socket)
        guard case .failed = try await admin.request(.identity) else {
            Issue.record("an identity before joining")
            return
        }
        _ = try await admin.request(.join(name: "laptop", invite: invite, key: key))
        try await eventually("the service joins") {
            guard case .status(let status) = try await admin.request(.status) else { return false }
            return status.network == .joined
        }
        #expect(registered() == id)
        guard case .identity(let back) = try await admin.request(.identity) else {
            Issue.record("no identity")
            return
        }
        #expect(back.key == key && back.name == "laptop")
        listener.close()
        await core.stop()

        let again = directory.appendingPathComponent("again")
        try NodeIdentity.saveKey(#require(back.key), for: back.name, in: again)
        let node = try await join(options: JoinOptions(name: back.name, invite: back.invite, stateDir: again.path))
        #expect(registered() == id)
        await node.close()
        await vps.close()
    }
}
