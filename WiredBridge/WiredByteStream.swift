import Foundation
import SkybertKit
import Wired

/// A wired stream as SkybertKit sees it.
public final class WiredByteStream: ByteStream, Sendable {
    private let stream: WiredStream
    private let closed = Locked(false)

    public init(_ stream: WiredStream) { self.stream = stream }

    public func read(max: Int) async throws -> Data? {
        if closed.withLock({ $0 }) { return nil }
        let data = try await stream.read(max: UInt32(clamping: max))
        return closed.withLock { $0 } ? nil : data
    }

    public func write(_ data: Data) async throws {
        if closed.withLock({ $0 }) { throw CancellationError() }
        try await stream.write(data: data)
    }

    /// Wired can only end our side. The peer sees that and ends its own, which finishes a pending
    /// read; whatever it still sends until then is dropped.
    public func close() {
        let first = closed.withLock { closed in
            defer { closed = true }
            return !closed
        }
        if first { Task { [stream] in try? await stream.finish() } }
    }
}

extension WiredNode {
    public func open(_ service: Service, on mac: String) async throws -> any ByteStream {
        WiredByteStream(try await dial(target: service.target(on: mac)))
    }
}
