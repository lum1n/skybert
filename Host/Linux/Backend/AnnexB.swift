import Foundation
import SkybertKit

extension EncodedPicture {
    /// From the start-code format encoders write to the one Apple's decoders take: parameter sets
    /// on their own, and a length before every other unit.
    init?(annexB bytes: UnsafeBufferPointer<UInt8>, codec: VideoCodec, isKeyframe: Bool) {
        var sets: [Data] = []
        var data = Data(capacity: bytes.count + 64)
        for unit in Self.units(bytes) {
            let content = UnsafeBufferPointer(rebasing: bytes[unit])
            switch (codec, codec == .hevc ? content[0] >> 1 & 0x3F : content[0] & 0x1F) {
            case (.hevc, 32...34), (.h264, 7...8):  // VPS, SPS, PPS
                if isKeyframe { sets.append(Data(buffer: content)) }
            case (.hevc, 35), (.hevc, 38), (.h264, 9), (.h264, 12): break  // delimiters and filler
            default:
                withUnsafeBytes(of: UInt32(content.count).bigEndian) { data.append(contentsOf: $0) }
                data.append(content)
            }
        }
        guard !data.isEmpty, !isKeyframe || sets.count >= (codec == .hevc ? 3 : 2) else { return nil }
        self.init(isKeyframe: isKeyframe, parameterSets: sets, data: data)
    }

    /// The units between start codes: 0 0 1, with any number of zeros before it.
    static func units(_ bytes: UnsafeBufferPointer<UInt8>) -> [Range<Int>] {
        var units: [Range<Int>] = []
        var start: Int?
        func end(at position: Int) {
            guard let start else { return }
            var end = position
            while end > start, bytes[end - 1] == 0 { end -= 1 }
            if end > start { units.append(start..<end) }
        }
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i + 2] > 1 {
                i += 3
            } else if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                end(at: i)
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        end(at: bytes.count)
        return units
    }
}
