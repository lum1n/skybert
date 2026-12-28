import Foundation

/// Carries each client's streams to the agent of the session that owns the screen, and moves
/// them to the next agent when someone logs in or out. It works in whole frames, so a client
/// never sees half a message from one session followed by the start of another.
public actor HostRouter {
    /// Opens a stream to an agent.
    public typealias Open = @Sendable (Service, _ peer: String) async throws -> any ByteStream

    private final class Link: Sendable {
        struct State {
            var backend: FrameStream?
            var closed = false
        }
        let id = UUID()
        let peer: String
        let service: Service
        let client: FrameStream
        let state = Locked(State())

        init(peer: String, service: Service, client: FrameStream) {
            self.peer = peer
            self.service = service
            self.client = client
        }

        var isClosed: Bool { state.withLock { $0.closed } }

        func closeBackend() {
            state.withLock { state in
                defer { state.backend = nil }
                return state.backend
            }?.close()
        }

        func close() {
            state.withLock { $0.closed = true }
            closeBackend()
            client.close()
        }
    }

    private var active: Open?
    private var generation = 0
    private var links: [UUID: Link] = [:]
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// Names of the devices connected now.
    public var connected: [String] {
        Set(links.values.filter { $0.service == .control }.map(\.peer)).sorted()
    }

    /// Another agent owns the screen now, or none does. Existing clients move over.
    public func activate(_ open: Open?) {
        active = open
        generation += 1
        for link in links.values { link.closeBackend() }
        wake()
    }

    /// Drops clients whose device is no longer allowed.
    public func keepOnly(peers: Set<String>) {
        for link in links.values where !peers.contains(link.peer) { link.close() }
        wake()
    }

    /// Serves one client stream until it ends.
    public func serve(_ stream: any ByteStream, service: Service, peer: String) async {
        let link = Link(peer: peer, service: service, client: FrameStream(stream, limit: service.frameLimit))
        links[link.id] = link
        defer {
            link.close()
            links[link.id] = nil
        }
        // Each new agent gets the client's hello, as if the client had just connected to it.
        guard let hello = try? await link.client.next() else { return }
        let uplink = Task {
            while !link.isClosed, let frame = try? await link.client.next() {
                // Between sessions there is nobody to type to.
                try? await link.state.withLock { $0.backend }?.write(frame)
            }
            link.close()
            self.wake()
        }
        await downlink(link, hello: hello)
        link.close()
        uplink.cancel()
    }

    private func downlink(_ link: Link, hello: Data) async {
        var toldSwitching = false
        while !link.isClosed {
            guard let open = active else {
                // Also for a client that connects now: it would take the silence for a lost connection.
                if !toldSwitching {
                    toldSwitching = true
                    await tellSwitching(link)
                    continue
                }
                await withCheckedContinuation { waiters.append($0) }
                continue
            }
            let current = generation
            guard let backend = await connect(link, open: open, hello: hello, generation: current) else {
                if generation == current { try? await Task.sleep(for: .milliseconds(200)) }
                continue
            }
            toldSwitching = false
            while let frame = try? await backend.next() {
                do {
                    try await link.client.write(frame)
                } catch {
                    link.close()
                }
            }
            link.closeBackend()
            // The agent ended the stream itself, unless it is about to be replaced or restarted.
            if generation == current { try? await Task.sleep(for: .milliseconds(500)) }
            if generation == current { return }
            toldSwitching = true
            await tellSwitching(link)
        }
    }

    private func tellSwitching(_ link: Link) async {
        guard link.service == .control, !link.isClosed, let notice = try? Wire.encode(HostMessage.state(.switching))
        else { return }
        try? await link.client.write(notice)
    }

    private func connect(_ link: Link, open: Open, hello: Data, generation current: Int) async -> FrameStream? {
        guard let stream = try? await open(link.service, link.peer) else { return nil }
        let backend = FrameStream(stream, limit: link.service.frameLimit)
        do {
            try await backend.write(hello)
        } catch {
            backend.close()
            return nil
        }
        // The session may have changed, or the client left, while the agent was answering.
        let usable = link.state.withLock { state in
            guard !state.closed, generation == current else { return false }
            state.backend = backend
            return true
        }
        if !usable { backend.close() }
        return usable ? backend : nil
    }

    private func wake() {
        let resumed = waiters
        waiters = []
        for waiter in resumed { waiter.resume() }
    }
}
