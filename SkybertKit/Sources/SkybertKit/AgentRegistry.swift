import Foundation

/// The daemon's side of its Unix socket: keeps track of agents, opens channels to them, points
/// the router at the one whose session owns the console, and serves the app.
public actor AgentRegistry {
    public struct Access: Sendable {
        /// Whether a user may change the daemon's settings.
        public var isAdmin: @Sendable (UInt32) -> Bool
        public init(isAdmin: @escaping @Sendable (UInt32) -> Bool) { self.isAdmin = isAdmin }
    }

    private struct Agent {
        let id: UUID
        let user: UInt32
        let kind: SessionKind
        var permissions: Permissions
        let link: FrameStream
    }

    private struct PendingChannel {
        let user: UInt32
        let continuation: CheckedContinuation<any ByteStream, Error>
    }

    public enum Failure: Error { case agentTimedOut }

    public typealias Dial = @Sendable (Service, _ computer: String) async throws -> any ByteStream

    private let router: HostRouter
    private let access: Access
    private let admin: @Sendable (AdminRequest) async -> AdminResponse
    private let dial: Dial
    private var agents: [Agent] = []
    private var pending: [UUID: PendingChannel] = [:]
    /// The user at the screen; 0 at the login window.
    private var consoleUser: UInt32 = 0
    private var activeID: UUID?

    public init(
        router: HostRouter, access: Access,
        dial: @escaping Dial = { _, _ in throw DialError("This service can't reach other computers.") },
        admin: @escaping @Sendable (AdminRequest) async -> AdminResponse
    ) {
        self.router = router
        self.access = access
        self.dial = dial
        self.admin = admin
    }

    private var active: Agent? { agents.first { $0.id == activeID } }
    public var activeSession: (kind: SessionKind, permissions: Permissions)? {
        active.map { ($0.kind, $0.permissions) }
    }

    public func setConsoleUser(_ user: UInt32) async {
        guard user != consoleUser else { return }
        consoleUser = user
        await selectAgent()
    }

    public func requestPermissions() async {
        guard let active, let command = try? Wire.encode(AgentCommand.requestPermissions) else { return }
        try? await active.link.write(command)
    }

    /// Lets go of every agent; they connect again to whichever daemon comes next.
    public func stop() { agents.forEach { $0.link.close() } }

    /// Serves one connection to the daemon's socket until it ends or becomes a channel.
    public func serve(_ stream: any ByteStream, user: UInt32) async {
        // Small reads until the kind is known: a channel's later bytes belong to someone else.
        guard let first = try? await Self.readFrame(stream, limit: 64 * 1024),
              let hello = try? Wire.decode(LocalHello.self, from: first)
        else { return stream.close() }
        switch hello {
        case .agent(let kind, let permissions):
            await serveAgent(stream, user: user, kind: kind, permissions: permissions)
        case .channel(let id):
            guard let channel = pending[id], channel.user == user else { return stream.close() }
            pending[id] = nil
            channel.continuation.resume(returning: stream)
        case .admin:
            await serveAdmin(stream, user: user)
        case .dial(let service, let computer):
            await serveDial(stream, user: user, service: service, computer: computer)
        }
    }

    /// Joins an app's connection to a stream to another computer, until either ends.
    private func serveDial(_ stream: any ByteStream, user: UInt32, service: Service, computer: String) async {
        defer { stream.close() }
        func answer(_ answer: DialAnswer) async throws {
            try await stream.write(FrameStream.encode(Wire.encode(answer)))
        }
        // Other computers let in this one, not a particular user, so it takes one who may speak for it.
        guard access.isAdmin(user) else {
            try? await answer(.failed("Only an administrator of this computer can view others."))
            return
        }
        let remote: any ByteStream
        do {
            remote = try await dial(service, computer)
        } catch {
            try? await answer(.failed(error.localizedDescription))
            return
        }
        defer { remote.close() }
        guard (try? await answer(.connected)) != nil else { return }
        await withTaskGroup(of: Void.self) { group in
            for (from, to) in [(stream, remote), (remote, stream)] {
                group.addTask {
                    while let data = try? await from.read(max: 256 * 1024), (try? await to.write(data)) != nil {}
                    // Reads don't notice cancellation, only this.
                    from.close()
                    to.close()
                }
            }
        }
    }

    private func serveAgent(_ stream: any ByteStream, user: UInt32, kind: SessionKind, permissions: Permissions) async {
        // Only root runs in the login window; anyone else claiming to would receive the password typed there.
        guard (kind == .loginWindow) == (user == 0) else { return stream.close() }
        let agent = Agent(
            id: UUID(), user: user, kind: kind, permissions: permissions,
            link: FrameStream(stream, limit: FrameStream.controlLimit))
        // The newest agent of a user wins: an old one is on its way out.
        agents.removeAll { old in
            guard old.user == user else { return false }
            old.link.close()
            return true
        }
        agents.append(agent)
        await selectAgent()
        while let frame = try? await agent.link.next() {
            guard let report = try? Wire.decode(AgentReport.self, from: frame),
                  let i = agents.firstIndex(where: { $0.id == agent.id })
            else { continue }
            switch report {
            case .permissions(let permissions): agents[i].permissions = permissions
            }
        }
        agent.link.close()
        agents.removeAll { $0.id == agent.id }
        await selectAgent()
    }

    private func serveAdmin(_ stream: any ByteStream, user: UInt32) async {
        let frames = FrameStream(stream, limit: FrameStream.controlLimit)
        while let frame = try? await frames.next() {
            var response = AdminResponse.failed("This version of the daemon doesn't know that request.")
            if let request = try? Wire.decode(AdminRequest.self, from: frame) {
                response = access.isAdmin(user)
                    ? await admin(request) : .failed("Only an administrator of this computer can manage Skybert.")
            }
            guard let data = try? Wire.encode(response), (try? await frames.write(data)) != nil else { break }
        }
        frames.close()
    }

    private func selectAgent() async {
        let chosen = agents.last { $0.user == consoleUser }
        guard chosen?.id != activeID else { return }
        activeID = chosen?.id
        guard let chosen else { return await router.activate(nil) }
        await router.activate { [weak self] service, peer in
            guard let self else { throw CancellationError() }
            return try await self.openChannel(to: chosen, service: service, peer: peer)
        }
    }

    private func openChannel(to agent: Agent, service: Service, peer: String) async throws -> any ByteStream {
        let id = UUID()
        let command = try Wire.encode(AgentCommand.open(id, service, peer: peer))
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = PendingChannel(user: agent.user, continuation: continuation)
            Task {
                do {
                    try await agent.link.write(command)
                    try await Task.sleep(for: .seconds(5))
                    self.failChannel(id, Failure.agentTimedOut)
                } catch {
                    self.failChannel(id, error)
                }
            }
        }
    }

    private func failChannel(_ id: UUID, _ error: Error) {
        pending.removeValue(forKey: id)?.continuation.resume(throwing: error)
    }

    /// Reads exactly one frame and not a byte more.
    static func readFrame(_ stream: any ByteStream, limit: Int) async throws -> Data? {
        func exactly(_ count: Int) async throws -> Data? {
            var data = Data()
            while data.count < count {
                guard let more = try await stream.read(max: count - data.count) else { return nil }
                data.append(more)
            }
            return data
        }
        guard let header = try await exactly(4) else { return nil }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard length <= limit else { throw FramingError.tooLarge(length) }
        return try await exactly(length)
    }
}
