import CoreMedia
import Foundation
import SkybertKit

/// Turns received frames into sample buffers for AVSampleBufferDisplayLayer, which decodes them.
public struct SampleBuilder {
    private var format: CMVideoFormatDescription?
    private var sets: [Data] = []
    private var epoch: UInt32?

    public init() {}

    /// The picture's size in pixels, once a keyframe has come.
    public var dimensions: CMVideoDimensions? { format.map(CMVideoFormatDescriptionGetDimensions) }

    /// Forgets the stream: nothing decodes until the next keyframe.
    public mutating func reset() {
        format = nil
        sets = []
        epoch = nil
    }

    /// Nil when the frame can't be decoded: its stream's keyframe hasn't been seen.
    public mutating func sample(for frame: VideoFrame) throws -> CMSampleBuffer? {
        if frame.isKeyframe {
            if format == nil || frame.parameterSets != sets {
                format = try Self.format(frame.parameterSets, codec: frame.codec)
                sets = frame.parameterSets
            }
            epoch = frame.epoch
        }
        guard let format, epoch == frame.epoch, !frame.data.isEmpty else { return nil }

        var block: CMBlockBuffer?
        try MediaError.check(
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: frame.data.count, blockAllocator: nil,
                customBlockSource: nil, offsetToData: 0, dataLength: frame.data.count,
                flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block),
            "Allocating a frame")
        try frame.data.withUnsafeBytes {
            try MediaError.check(
                CMBlockBufferReplaceDataBytes(
                    with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: $0.count),
                "Copying a frame")
        }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMTime(seconds: frame.captureTime, preferredTimescale: 1_000_000),
            decodeTimeStamp: .invalid)
        var size = frame.data.count
        var sample: CMSampleBuffer?
        try MediaError.check(
            CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                sampleSizeArray: &size, sampleBufferOut: &sample),
            "Wrapping a frame")
        // Show it as soon as it is decoded, whatever its timestamp.
        if let sample,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0
        {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    private static func format(_ sets: [Data], codec: VideoCodec) throws -> CMVideoFormatDescription {
        // CoreMedia crashes on some malformed input, such as empty sets.
        guard sets.count >= (codec == .hevc ? 3 : 2), sets.allSatisfy({ !$0.isEmpty }) else {
            throw MediaError(operation: "Reading the video format", status: kCMFormatDescriptionError_InvalidParameter)
        }
        // NSData gives each set a stable address for as long as `owners` lives.
        let owners = sets.map { $0 as NSData }
        return try withExtendedLifetime(owners) {
            let pointers = owners.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
            let sizes = owners.map(\.length)
            var format: CMFormatDescription?
            try MediaError.check(
                codec == .hevc
                    ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                        parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
                    : CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                        parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format),
                "Reading the video format")
            return format!
        }
    }
}
