import CSkybert
import Foundation
import SkybertKit
import Testing

@testable import SkybertLinux

@Suite struct AnnexBTests {
    func picture(_ bytes: [UInt8], _ codec: VideoCodec, keyframe: Bool) -> EncodedPicture? {
        bytes.withUnsafeBufferPointer { EncodedPicture(annexB: $0, codec: codec, isKeyframe: keyframe) }
    }

    @Test func separatesParameterSetsAndPrefixesLengths() throws {
        let encoded = try #require(picture(
            [0, 0, 0, 1, 0x67, 1, 0, 0, 1, 0x68, 2, 0, 0, 0, 1, 0x65, 0, 0, 3, 1, 9], .h264, keyframe: true))
        #expect(encoded.parameterSets == [Data([0x67, 1]), Data([0x68, 2])])
        #expect(encoded.data == Data([0, 0, 0, 6, 0x65, 0, 0, 3, 1, 9]))
    }

    @Test func keepsEverySliceAndDropsDelimiters() throws {
        let encoded = try #require(picture(
            [0, 0, 0, 1, 0x46, 1, 0x50, 0, 0, 1, 0x02, 1, 7, 0, 0, 1, 0x02, 1, 8], .hevc, keyframe: false))
        #expect(encoded.parameterSets.isEmpty)
        #expect(encoded.data == Data([0, 0, 0, 3, 2, 1, 7, 0, 0, 0, 3, 2, 1, 8]))
    }

    @Test func refusesKeyframesWithoutParameterSets() {
        #expect(picture([0, 0, 1, 0x65, 1], .h264, keyframe: true) == nil)
        #expect(picture([], .h264, keyframe: false) == nil)
    }
}

@Suite struct KeyTests {
    @Test func everyMacKeyHasALinuxOne() {
        let usages = (UInt16(0)...0xFF).filter { KeyMap.virtualKey(for: $0) != nil }
        #expect(usages.allSatisfy { KeyMap.evdevKey(for: $0) != nil })
        // From linux/input-event-codes.h: Q, 0, enter, F12, up, right super.
        #expect([0x14, 0x27, 0x28, 0x45, 0x52, 0xE7].map { KeyMap.evdevKey(for: $0) } == [16, 11, 28, 88, 103, 126])
    }
}

@Suite struct EncoderTests {
    /// libx264 needs no particular hardware.
    @Test func encodesAndChangesBitrate() throws {
        setenv("SKYBERT_ENCODER", "libx264", 1)
        defer { unsetenv("SKYBERT_ENCODER") }
        let width = 640, height = 360
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let display = DisplayInfo(id: 1, name: "x", width: 320, height: 180, scale: 2)
        for retina in [true, false] {
            try pixels.withUnsafeMutableBufferPointer { pixels in
                var picture = sky_picture()
                picture.data = UnsafePointer(pixels.baseAddress)
                picture.stride = Int32(width * 4)
                picture.width = Int32(width)
                picture.height = Int32(height)
                picture.format = sky_pixel_format_xrgb
                let encoder = try Encoder(
                    picture, display: display, codec: .h264, settings: VideoSettings(retina: retina))
                for i in 0..<10 {
                    for p in 0..<pixels.count { pixels[p] = UInt8.random(in: 0...255) }
                    let encoded = try #require(encoder.encode(
                        picture, keyframe: i % 4 == 0, bitrate: 1_000_000 + i * 100_000))
                    #expect(encoded.isKeyframe == (i % 4 == 0))
                    #expect(encoded.parameterSets.count == (encoded.isKeyframe ? 2 : 0))
                }
            }
        }
        #expect(throws: LinuxError.self) {
            _ = try Encoder(sky_picture(), display: display, codec: .hevc, settings: VideoSettings())
        }
    }
}
