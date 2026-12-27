import Foundation

/// One encoded picture, as sent on the video stream.
///
/// Layout, big-endian: codec (1), flags (1), parameter set count (1), display id (4),
/// epoch (4), sequence (4), capture time in microseconds (8), then each parameter set
/// as length (2) and bytes, then the access unit with 4-byte NAL lengths.
public struct VideoFrame: Sendable, Equatable {
    public var codec: VideoCodec
    public var isKeyframe: Bool
    public var display: UInt32
    /// Changes whenever the host starts a new stream of frames, so late acks don't count.
    public var epoch: UInt32
    public var sequence: UInt32
    /// Seconds on the host's monotonic clock.
    public var captureTime: Double
    /// VPS, SPS and PPS (HEVC) or SPS and PPS (H.264). On every keyframe.
    public var parameterSets: [Data]
    public var data: Data

    public enum ParseError: Error { case malformed }

    static let headerSize = 23

    public init(
        codec: VideoCodec, isKeyframe: Bool, display: UInt32, epoch: UInt32, sequence: UInt32, captureTime: Double,
        parameterSets: [Data], data: Data
    ) {
        self.codec = codec
        self.isKeyframe = isKeyframe
        self.display = display
        self.epoch = epoch
        self.sequence = sequence
        self.captureTime = captureTime
        self.parameterSets = parameterSets
        self.data = data
    }

    public func encoded() -> Data {
        var out = Data(capacity: Self.headerSize + parameterSets.reduce(0) { $0 + $1.count + 2 } + data.count)
        out.append(codec == .hevc ? 1 : 2)
        out.append(isKeyframe ? 1 : 0)
        out.append(UInt8(parameterSets.count))
        out.appendBigEndian(display)
        out.appendBigEndian(epoch)
        out.appendBigEndian(sequence)
        out.appendBigEndian(UInt64(max(0, captureTime) * 1_000_000))
        for set in parameterSets {
            out.appendBigEndian(UInt16(set.count))
            out.append(set)
        }
        out.append(data)
        return out
    }

    public init(decoding bytes: Data) throws {
        var rest = bytes[...]
        func take(_ n: Int) throws -> Data {
            guard rest.count >= n else { throw ParseError.malformed }
            defer { rest = rest.dropFirst(n) }
            return Data(rest.prefix(n))
        }
        func int<T: FixedWidthInteger>(_: T.Type) throws -> T {
            try take(MemoryLayout<T>.size).reduce(0) { $0 << 8 | T($1) }
        }
        switch try int(UInt8.self) {
        case 1: codec = .hevc
        case 2: codec = .h264
        default: throw ParseError.malformed
        }
        isKeyframe = try int(UInt8.self) & 1 == 1
        let sets = Int(try int(UInt8.self))
        display = try int(UInt32.self)
        epoch = try int(UInt32.self)
        sequence = try int(UInt32.self)
        captureTime = Double(try int(UInt64.self)) / 1_000_000
        parameterSets = []
        for _ in 0..<sets { parameterSets.append(try take(Int(try int(UInt16.self)))) }
        data = Data(rest)
    }
}
