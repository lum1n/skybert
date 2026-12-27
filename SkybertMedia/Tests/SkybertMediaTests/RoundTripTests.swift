import CoreMedia
import SkybertKit
import VideoToolbox
import XCTest
@testable import SkybertMedia

/// Needs a Mac: encodes with VideoToolbox, sends through the wire format, and decodes again.
final class RoundTripTests: XCTestCase {
    func testHEVC() throws { try roundTrip(.hevc) }
    func testH264() throws { try roundTrip(.h264) }

    private func roundTrip(_ codec: VideoCodec) throws {
        let encoder = try VideoEncoder(width: 640, height: 480, codec: codec, maxFPS: 60)
        let pictures = Locked<[EncodedPicture?]>([])
        for i in 0..<10 {
            encoder.encode(
                try gray(UInt8(i * 20)), time: CMTime(value: CMTimeValue(i), timescale: 60), keyframe: i == 0 || i == 5,
                bitrate: 4_000_000
            ) { picture in pictures.withLock { $0.append(picture) } }
        }
        encoder.finish()
        let encoded = try pictures.withLock { try $0.map { try XCTUnwrap($0) } }
        XCTAssertEqual(encoded.map(\.isKeyframe), (0..<10).map { $0 == 0 || $0 == 5 })

        var builder = SampleBuilder()
        var decoder: VTDecompressionSession?
        for (i, picture) in encoded.enumerated() {
            let frame = try VideoFrame(decoding: VideoFrame(
                codec: codec, isKeyframe: picture.isKeyframe, display: 1, epoch: 1, sequence: UInt32(i),
                captureTime: Double(i) / 60, parameterSets: picture.parameterSets, data: picture.data).encoded())
            let sample = try XCTUnwrap(try builder.sample(for: frame))
            if decoder == nil {
                try MediaError.check(VTDecompressionSessionCreate(
                    allocator: nil, formatDescription: try XCTUnwrap(CMSampleBufferGetFormatDescription(sample)),
                    decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil,
                    decompressionSessionOut: &decoder), "decoder")
            }
            let brightness = Locked<Int?>(nil)
            let status = VTDecompressionSessionDecodeFrame(
                try XCTUnwrap(decoder), sampleBuffer: sample, flags: [], infoFlagsOut: nil
            ) { _, _, image, _, _ in
                guard let image else { return }
                CVPixelBufferLockBaseAddress(image, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
                let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) ?? CVPixelBufferGetBaseAddress(image)
                brightness.withLock { $0 = base.map { Int($0.load(as: UInt8.self)) } }
            }
            XCTAssertEqual(status, noErr)
            XCTAssertEqual(try XCTUnwrap(brightness.withLock { $0 }), i * 20, accuracy: 12)
        }
        XCTAssertEqual(builder.dimensions?.width, 640)
        XCTAssertEqual(builder.dimensions?.height, 480)
    }

    func testWaitsForAKeyframe() throws {
        var builder = SampleBuilder()
        let frame = VideoFrame(
            codec: .hevc, isKeyframe: false, display: 1, epoch: 1, sequence: 0, captureTime: 0, parameterSets: [],
            data: Data([0, 0, 0, 1, 2]))
        XCTAssertNil(try builder.sample(for: frame))
    }

    private func gray(_ luma: UInt8) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, 640, 480, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let image = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        for (plane, value) in [(0, luma), (1, 128)] {
            memset(
                CVPixelBufferGetBaseAddressOfPlane(image, plane), Int32(value),
                CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane))
        }
        return image
    }
}
