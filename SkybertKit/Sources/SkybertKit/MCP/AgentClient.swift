import Foundation

/// Asks other computers on behalf of a software agent, through this computer's daemon.
public struct AgentClient: Sendable {
    public typealias Dial = @Sendable (_ computer: String) async throws -> any ByteStream

    private let status: @Sendable () async throws -> HostStatus
    private let dial: Dial
    private let timeout: Double

    public init(
        timeout: Double = 30, status: @escaping @Sendable () async throws -> HostStatus, dial: @escaping Dial
    ) {
        self.timeout = timeout
        self.status = status
        self.dial = dial
    }

    /// Through the daemon on this computer.
    public init(path: String = LocalPaths.socket) {
        self.init {
            let response: AdminResponse
            do {
                response = try await AdminClient(path: path).request(.status)
            } catch is SocketError {
                throw DialError("The Skybert service isn't running on this computer.")
            }
            switch response {
            case .status(let status): return status
            case .failed(let why): throw DialError(why)
            case .invite, .identity: throw DialError("The Skybert service gave an odd answer.")
            }
        } dial: { try await DaemonDialer(path: path).dial(.agent, on: $0) }
    }

    /// The other computers in the network.
    public func computers() async throws -> [NetworkMember] {
        let status = try await status()
        switch status.network {
        case .joined: return status.members.filter { !$0.isAnchor }
        case .joining: throw DialError("This computer is still joining its Skybert network. Try again in a moment.")
        case .notConfigured: throw DialError("This computer isn't in a Skybert network. Set up Skybert here first.")
        case .failed(let why): throw DialError("This computer can't join its Skybert network: \(why)")
        }
    }

    /// Never asks twice, since the first may have been carried out. Cancelling closes the stream, which
    /// also stops the other computer.
    public func request(_ request: AgentRequest, on computer: String) async throws -> AgentReply {
        guard NodeName.isValid(computer) else { throw DialError("“\(computer)” isn't a computer's name.") }
        let call = Call()
        let limit = Task { [timeout] in
            try await Task.sleep(for: .seconds(timeout))
            call.finish(.failure(DialError("\(computer) didn't answer in time.")))
        }
        defer { limit.cancel() }
        let reply = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard call.begin(continuation) else { return }
                // On its own, because dialing can't be interrupted.
                Task {
                    do {
                        let stream = try await dial(computer)
                        guard call.adopt(stream) else { return stream.close() }
                        let frames = FrameStream(stream, limit: Service.agent.frameLimit)
                        try await frames.write(Wire.encode(request))
                        guard let data = try await frames.next() else {
                            throw DialError("The connection to \(computer) was lost. It may have done some of what was asked.")
                        }
                        call.finish(.success(try Wire.decode(AgentReply.self, from: data)))
                    } catch {
                        call.finish(.failure(await explain(error, computer: computer)))
                    }
                }
            }
        } onCancel: {
            call.finish(.failure(CancellationError()))
        }
        if case .failed(let why) = reply { throw DialError(why) }
        return reply
    }

    private func explain(_ error: Error, computer: String) async -> Error {
        let name = (try? await status())?.name ?? "this computer"
        return DialError(DialError.explain(error, computer: computer, deviceName: name, service: .agent))
    }

    /// The first outcome counts, and ends the stream.
    private final class Call: Sendable {
        private struct State {
            var continuation: CheckedContinuation<AgentReply, Error>?
            var result: Result<AgentReply, Error>?
            var stream: (any ByteStream)?
        }
        private let state = Locked(State())

        /// False if it is over already.
        func begin(_ continuation: CheckedContinuation<AgentReply, Error>) -> Bool {
            let result = state.withLock { state in
                if state.result == nil { state.continuation = continuation }
                return state.result
            }
            if let result { continuation.resume(with: result) }
            return result == nil
        }

        func adopt(_ stream: any ByteStream) -> Bool {
            state.withLock { state in
                guard state.result == nil else { return false }
                state.stream = stream
                return true
            }
        }

        func finish(_ result: Result<AgentReply, Error>) {
            let old = state.withLock { state -> State? in
                guard state.result == nil else { return nil }
                defer {
                    state.result = result
                    state.continuation = nil
                    state.stream = nil
                }
                return state
            }
            old?.stream?.close()
            old?.continuation?.resume(with: result)
        }
    }
}
