import Foundation

/// An agent's connection to the daemon: announces the session and serves the streams it is asked to.
public struct AgentLink: Sendable {
    private let path: String
    private let kind: SessionKind
    private let server: HostServer
    private let permissions: @Sendable () -> Permissions
    private let requestPermissions: @Sendable () -> Void

    public init(
        path: String = LocalPaths.socket, kind: SessionKind, backend: any HostBackend,
        requestPermissions: @escaping @Sendable () -> Void = {}, permissions: @escaping @Sendable () -> Permissions
    ) {
        self.path = path
        self.kind = kind
        self.permissions = permissions
        self.requestPermissions = requestPermissions
        server = HostServer(backend: backend)
    }

    /// Runs until the daemon goes away or the task is cancelled.
    public func run() async throws {
        let socket = try UnixSocket.connect(to: path)
        let frames = FrameStream(socket, limit: FrameStream.controlLimit)
        let first = permissions()
        try await frames.write(Wire.encode(LocalHello.agent(kind, first)))
        // Permissions change in System Settings, without telling anyone.
        let reports = Task {
            var last = first
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(2))
                let now = permissions()
                guard now != last else { continue }
                try await frames.write(Wire.encode(AgentReport.permissions(now)))
                last = now
            }
        }
        defer {
            reports.cancel()
            frames.close()
        }
        try await withTaskCancellationHandler {
            while let frame = try await frames.next() {
                guard let command = try? Wire.decode(AgentCommand.self, from: frame) else { continue }
                switch command {
                case .requestPermissions: requestPermissions()
                case .open(let id, let service, let peer):
                    Task {
                        guard let channel = try? UnixSocket.connect(to: path) else { return }
                        guard let hello = try? Wire.encode(LocalHello.channel(id)),
                              (try? await channel.write(FrameStream.encode(hello))) != nil
                        else { return channel.close() }
                        await server.serve(channel, service: service, peer: peer)
                    }
                }
            }
        } onCancel: {
            frames.close()
        }
    }
}

/// The menu bar app's requests to the daemon, one connection each.
public struct AdminClient: Sendable {
    private let path: String

    public init(path: String = LocalPaths.socket) { self.path = path }

    public func request(_ request: AdminRequest) async throws -> AdminResponse {
        let socket = try UnixSocket.connect(to: path)
        let frames = FrameStream(socket, limit: FrameStream.controlLimit)
        defer { frames.close() }
        try await frames.write(Wire.encode(LocalHello.admin))
        try await frames.write(Wire.encode(request))
        guard let answer = try await frames.next() else { throw FramingError.truncated }
        return try Wire.decode(AdminResponse.self, from: answer)
    }
}
