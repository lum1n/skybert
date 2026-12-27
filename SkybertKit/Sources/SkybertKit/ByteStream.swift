import Foundation

/// A reliable, ordered, two-way byte stream: a wired stream, a Unix socket or, in tests, memory.
public protocol ByteStream: Sendable {
    /// Up to `max` bytes; nil at end of stream.
    func read(max: Int) async throws -> Data?
    /// Writes all of `data`. Concurrent writes never interleave.
    func write(_ data: Data) async throws
    /// Ends the stream. Pending and later reads finish.
    func close()
}

/// A value behind a lock.
public final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    public init(_ value: Value) { self.value = value }

    public func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

public enum MonotonicClock {
    /// Seconds since boot. On Apple platforms this is the clock capture timestamps use.
    public static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
}
