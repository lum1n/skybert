import Foundation

public enum FramingError: Error, Equatable {
    case tooLarge(Int)
    case truncated
}

/// Splits a byte stream into frames: a big-endian UInt32 length, then that many bytes.
public struct FrameDecoder: Sendable {
    public let limit: Int
    private var buffer = Data()
    private var offset = 0

    public init(limit: Int) { self.limit = limit }

    /// Whether bytes of an unfinished frame are waiting.
    public var hasPartialFrame: Bool { buffer.count > offset }

    public mutating func append(_ data: Data) { buffer.append(data) }

    public mutating func next() throws -> Data? {
        let available = buffer.count - offset
        guard available >= 4 else { return nil }
        let start = buffer.startIndex + offset
        let length = buffer[start..<start + 4].reduce(0) { $0 << 8 | Int($1) }
        guard length <= limit else { throw FramingError.tooLarge(length) }
        guard available >= 4 + length else { return nil }
        // A copy, so frames are zero-based and don't keep the buffer alive.
        let frame = Data(buffer[(start + 4)..<(start + 4 + length)])
        offset += 4 + length
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        } else if offset > 1 << 20 {
            buffer = Data(buffer[(buffer.startIndex + offset)...])
            offset = 0
        }
        return frame
    }
}

/// Reads and writes frames on a stream. One task reads; any task may write.
public actor FrameStream {
    public static let controlLimit = 4 << 20
    public static let videoLimit = 32 << 20

    public nonisolated let stream: any ByteStream
    private var decoder: FrameDecoder

    public init(_ stream: any ByteStream, limit: Int) {
        self.stream = stream
        decoder = FrameDecoder(limit: limit)
    }

    /// The next frame, or nil when the stream ends between frames.
    public func next() async throws -> Data? {
        while true {
            if let frame = try decoder.next() { return frame }
            guard let data = try await stream.read(max: 256 * 1024) else {
                if decoder.hasPartialFrame { throw FramingError.truncated }
                return nil
            }
            decoder.append(data)
        }
    }

    public nonisolated func write(_ frame: Data) async throws {
        try await stream.write(Self.encode(frame))
    }

    public nonisolated func close() { stream.close() }

    public static func encode(_ frame: Data) -> Data {
        var out = Data(capacity: frame.count + 4)
        out.appendBigEndian(UInt32(frame.count))
        out.append(frame)
        return out
    }
}

extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
