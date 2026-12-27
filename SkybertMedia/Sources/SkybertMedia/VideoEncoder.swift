import CoreMedia
import Foundation
import SkybertKit
import VideoToolbox

public struct MediaError: LocalizedError {
    public let operation: String
    public let status: OSStatus
    public var errorDescription: String? { "\(operation) failed (\(status))" }

    static func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw MediaError(operation: operation, status: status) }
    }
}

/// A real-time VideoToolbox encoder: no frame reordering, keyframes only on request.
/// Not thread-safe; use it from one queue. Output arrives on VideoToolbox's own.
public final class VideoEncoder {
    private let session: VTCompressionSession
    private let codec: VideoCodec
    private var bitrate = 0

    public init(width: Int, height: Int, codec: VideoCodec, maxFPS: Int) throws {
        self.codec = codec
        var created: VTCompressionSession?
        try MediaError.check(
            VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height),
                codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &created),
            "Creating the \(codec.rawValue) encoder")
        session = created!
        let required: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (
                kVTCompressionPropertyKey_ProfileLevel,
                codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
            ),
        ]
        for (key, value) in required {
            try MediaError.check(VTSessionSetProperty(session, key: key, value: value), "Setting \(key)")
        }
        // Hints: not every encoder has all of these.
        let hints: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_ExpectedFrameRate, maxFPS as CFNumber),
            (kVTCompressionPropertyKey_MaxFrameDelayCount, 0 as CFNumber),
            (kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue),
            // The stream is reliable, so periodic keyframes would only cost bandwidth.
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, Int32.max as CFNumber),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 86_400 as CFNumber),
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ]
        for (key, value) in hints { VTSessionSetProperty(session, key: key, value: value) }
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit { VTCompressionSessionInvalidate(session) }

    /// Calls `done` exactly once, with nil if the encoder dropped the picture.
    public func encode(
        _ image: CVImageBuffer, time: CMTime, keyframe: Bool, bitrate: Int,
        done: @escaping @Sendable (EncodedPicture?) -> Void
    ) {
        if bitrate != self.bitrate {
            self.bitrate = bitrate
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
            // At most 1.5 times the average over any second.
            VTSessionSetProperty(
                session, key: kVTCompressionPropertyKey_DataRateLimits, value: [bitrate * 3 / 16, 1] as CFArray)
        }
        let codec = codec
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: image, presentationTimeStamp: time, duration: .invalid,
            frameProperties: keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
            infoFlagsOut: nil
        ) { status, _, sample in
            guard status == noErr, let sample else { return done(nil) }
            done(EncodedPicture(sample, codec: codec))
        }
        if status != noErr { done(nil) }
    }

    /// Waits until every `done` has been called.
    public func finish() {
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }
}

extension EncodedPicture {
    /// Nil if the sample holds no picture.
    init?(_ sample: CMSampleBuffer, codec: VideoCodec) {
        guard let block = CMSampleBufferGetDataBuffer(sample), CMBlockBufferGetDataLength(block) > 0 else { return nil }
        var data = Data(count: CMBlockBufferGetDataLength(block))
        let copied = data.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
        }
        guard copied == noErr else { return nil }
        let attachments =
            CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        var sets: [Data] = []
        if isKeyframe {
            guard let format = CMSampleBufferGetFormatDescription(sample),
                  let found = Self.parameterSets(of: format, codec: codec)
            else { return nil }
            sets = found
        }
        self.init(isKeyframe: isKeyframe, parameterSets: sets, data: data)
    }

    private static func parameterSets(of format: CMFormatDescription, codec: VideoCodec) -> [Data]? {
        func set(_ index: Int) -> (data: Data?, count: Int) {
            var pointer: UnsafePointer<UInt8>?
            var size = 0, count = 0
            let status =
                codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            guard status == noErr, let pointer else { return (nil, 0) }
            return (Data(bytes: pointer, count: size), count)
        }
        let first = set(0)
        guard first.count > 0 else { return nil }
        let sets = (0..<first.count).compactMap { set($0).data }
        return sets.count == first.count ? sets : nil
    }
}
