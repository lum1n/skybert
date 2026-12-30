import Foundation
import SkybertKit
import Wired
import WiredBridge

/// The daemon without its operating system parts: the wired node, who may connect, and the
/// routing between the two.
public actor DaemonCore {
    private let directory: URL
    private var config: HostConfig
    private let router: HostRouter
    private var registry: AgentRegistry!
    private var node: WiredNode?
    private var network = HostStatus.Network.notConfigured
    private var joining: Task<Void, Never>?
    private var listeners: [WiredListener] = []
    private var accepting: [Task<Void, Never>] = []
    /// Changing who may connect means closing and reopening the services; one change at a time.
    private var relisten: Task<Void, Never>?
    private let log: @Sendable (String) -> Void
    private let rightsChanged: @Sendable (_ granted: Set<AgentRight>) -> Void

    private var configURL: URL { directory.appendingPathComponent("config.json") }
    private var stateDirectory: URL { directory.appendingPathComponent("wired") }

    /// `rightsChanged` hears at the start, and on changes, what the agents of any device may do.
    /// `directory` holds the config and the node's identity, and must be private to the daemon's user.
    public init(
        directory: URL, access: AgentRegistry.Access,
        rightsChanged: @escaping @Sendable (_ granted: Set<AgentRight>) -> Void = { _ in },
        log: @escaping @Sendable (String) -> Void
    ) throws {
        self.rightsChanged = rightsChanged
        self.directory = directory
        self.log = log
        config = try HostConfig.load(from: directory.appendingPathComponent("config.json"))
        let router = HostRouter()
        self.router = router
        registry = nil
        let handler = Locked<DaemonCoreReference>(DaemonCoreReference())
        registry = AgentRegistry(router: router, access: access, dial: { service, computer in
            guard let core = handler.withLock({ $0.core }) else { throw Problem(errorDescription: "The service is stopping.") }
            return try await core.dial(service, on: computer)
        }) { request in
            guard let core = handler.withLock({ $0.core }) else { return .failed("The daemon is stopping.") }
            return await core.handle(request)
        }
        handler.withLock { $0.core = self }
    }

    public func start() {
        rightsChanged(grantedRights)
        guard let name = config.name, let invite = config.invite else { return }
        connect(name: name, invite: invite)
    }

    public func stop() async {
        await disconnect()
        await registry.stop()
    }

    public func serve(_ stream: any ByteStream, user: UInt32) async { await registry.serve(stream, user: user) }
    public func setConsoleUser(_ user: UInt32) async { await registry.setConsoleUser(user) }

    func handle(_ request: AdminRequest) async -> AdminResponse {
        do {
            switch request {
            case .status: break
            case .join(let name, let invite, let key): try await join(name: name, invite: invite, key: key)
            case .leave: try await leave()
            case .setAllowed(let names): try await change { $0.allowed = names }
            case .setAgents(let rights): try await change { $0.agentRights = rights }
            case .requestPermissions: await registry.requestPermissions()
            case .invite:
                guard let node else { return .failed("This computer hasn't joined a network.") }
                return .invite(node.invite())
            case .identity:
                guard let name = config.name, let invite = config.invite else {
                    return .failed("This computer hasn't joined a network.")
                }
                return .identity(NodeIdentity(
                    name: name, invite: node?.invite() ?? invite,
                    key: NodeIdentity.loadKey(for: name, in: stateDirectory)))
            }
            return .status(await status())
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    public func status() async -> HostStatus {
        let session = await registry.activeSession
        return HostStatus(
            name: config.name, network: network,
            members: (node?.members() ?? [])
                .filter { $0.name != config.name }
                .map { member in
                    NetworkMember(
                        name: member.name, isAnchor: member.anchor,
                        isDirect: node?.path(node: member.name).map { $0 == .direct })
                }
                .sorted { $0.name < $1.name },
            allowed: config.allowed, connected: await router.connected, session: session?.kind,
            permissions: session?.permissions, agentRights: config.agentRights ?? [:], agentsActive: await router.agentsActive)
    }

    private func dial(_ service: Service, on computer: String) async throws -> any ByteStream {
        guard let node else { throw Problem(errorDescription: "This computer hasn't joined the network yet.") }
        guard computer != config.name else { throw Problem(errorDescription: "That is this computer.") }
        return try await node.open(service, on: computer)
    }

    private struct Problem: LocalizedError {
        let errorDescription: String?
    }

    private func join(name: String, invite: String, key: Data?) async throws {
        guard NodeName.isValid(name) else {
            throw Problem(errorDescription: "Names use a-z, 0-9 and dashes, up to 63 characters.")
        }
        let invite = invite.trimmingCharacters(in: .whitespacesAndNewlines)
        guard invite.hasPrefix("wired1") else { throw Problem(errorDescription: "That isn't a wired invite.") }
        guard key.map(NodeIdentity.isValidKey) ?? true else { throw Problem(errorDescription: "That isn't a node's key.") }
        var changed = config
        changed.name = name
        changed.invite = invite
        try save(changed)
        await disconnect()
        if let key { try NodeIdentity.saveKey(key, for: name, in: stateDirectory) }
        connect(name: name, invite: invite)
    }

    private func leave() async throws {
        try save(HostConfig())
        await disconnect()
    }

    /// Changes who may connect.
    private func change(_ edit: (inout HostConfig) -> Void) async throws {
        var changed = config
        edit(&changed)
        changed.allowed = Set(changed.allowed.filter(NodeName.isValid)).sorted()
        changed.agentRights = changed.agentRights?.filter { NodeName.isValid($0.key) && !$0.value.isEmpty }
        guard changed != config else { return }
        try save(changed)
        await router.keepOnly(peers: Set(changed.allowed), agents: changed.agentRights ?? [:])
        await listenAgain()
    }

    private func save(_ new: HostConfig) throws {
        try new.save(to: configURL)
        let before = grantedRights
        config = new
        if grantedRights != before { rightsChanged(grantedRights) }
    }

    private var grantedRights: Set<AgentRight> {
        (config.agentRights ?? [:]).values.reduce(into: []) { $0.formUnion($1) }
    }

    private func connect(name: String, invite: String) {
        network = .joining
        let options = JoinOptions(name: name, invite: invite, stateDir: stateDirectory.path)
        joining = Task {
            var pause = 2.0
            while !Task.isCancelled {
                do {
                    let node = try await Wired.join(options: options)
                    // `join` can't be cancelled, so the user may have moved on meanwhile.
                    guard !Task.isCancelled else { return await node.close() }
                    self.node = node
                    self.network = .joined
                    self.log("joined as \(name)")
                    await self.listenAgain()
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self.network = .failed(error.localizedDescription)
                    self.log("joining failed: \(error.localizedDescription)")
                    try? await Task.sleep(for: .seconds(pause))
                    pause = min(pause * 2, 60)
                }
            }
        }
    }

    private func disconnect() async {
        joining?.cancel()
        joining = nil
        network = .notConfigured
        stopListening()
        await router.keepOnly(peers: [])
        let old = node
        node = nil
        await old?.close()
    }

    private func stopListening() {
        listeners.forEach { $0.close() }
        accepting.forEach { $0.cancel() }
        listeners = []
        accepting = []
    }

    private func listenAgain() async {
        let previous = relisten
        let task = Task {
            await previous?.value
            await self.openServices()
        }
        relisten = task
        await task.value
    }

    private func openServices() async {
        stopListening()
        guard let node else { return }
        for service in Service.allCases {
            // wired frees a service's name moments after its listener closes.
            for attempt in 1...50 {
                do {
                    let listener = try node.listen(service: service.rawValue, allow: config.allowed(for: service))
                    listeners.append(listener)
                    accepting.append(accept(listener, service: service))
                    break
                } catch {
                    if attempt == 50 { log("can't listen for \(service.rawValue): \(error.localizedDescription)") }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
    }

    private func accept(_ listener: WiredListener, service: Service) -> Task<Void, Never> {
        Task { [router] in
            do {
                while let stream = try await listener.accept() {
                    let peer = stream.peerName()
                    // The list may have changed while this stream was on its way.
                    guard self.config.allowed(for: service).contains(peer) else {
                        WiredByteStream(stream).close()
                        continue
                    }
                    let rights = self.config.agentRights?[peer] ?? []
                    Task { await router.serve(WiredByteStream(stream), service: service, peer: peer, rights: rights) }
                }
            } catch {
                self.log("accepting \(service.rawValue) failed: \(error.localizedDescription)")
            }
        }
    }
}

/// Lets the registry's callback reach the core without keeping it alive.
private struct DaemonCoreReference: Sendable {
    weak var core: DaemonCore?
}
