import CoreMedia
import Foundation
import IOKit.pwr_mgt
import ScreenCaptureKit
import SkybertKit
import SkybertMedia

/// Captures one display and encodes the pictures the pump admits.
final class DisplayCapture: NSObject, VideoSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private struct Picture {
        let image: CVImageBuffer
        let time: CMTime
    }

    private let display: DisplayInfo
    private let settings: VideoSettings
    private let pump: VideoPump
    private let onFailure: @Sendable (String) -> Void
    private let width: Int
    private let height: Int
    // Everything below is only touched on `queue`.
    private let queue = DispatchQueue(label: "skybert.capture", qos: .userInteractive)
    private let encoder: VideoEncoder
    private var stream: SCStream?
    /// The newest picture, kept because a still screen sends no more.
    private var latest: Picture?
    private var latestIsPending = false
    private var lastEncodeTime = CMTime.zero
    private var stopped = false
    private var assertion = IOPMAssertionID(0)

    init(
        display: DisplayInfo, codec: VideoCodec, settings: VideoSettings, pump: VideoPump,
        onFailure: @escaping @Sendable (String) -> Void
    ) throws {
        self.display = display
        self.settings = settings
        self.pump = pump
        self.onFailure = onFailure
        let scale = settings.retina ? display.scale : 1
        // 4:2:0 video needs even sides.
        width = Int(display.width * scale) & ~1
        height = Int(display.height * scale) & ~1
        encoder = try VideoEncoder(width: width, height: height, codec: codec, maxFPS: settings.maxFPS)
    }

    func start() async throws {
        keepDisplayAwake()
        try await startStream()
    }

    private func startStream() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let target = content.displays.first(where: { $0.displayID == display.id }) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "The display is gone."])
        }
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.maxFPS))
        configuration.queueDepth = 5
        // The client draws the pointer itself, so it moves without waiting for video.
        configuration.showsCursor = false
        let stream = SCStream(
            filter: SCContentFilter(display: target, excludingWindows: []), configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        let stopped = queue.sync {
            if !self.stopped { self.stream = stream }
            return self.stopped
        }
        if stopped { try? await stream.stopCapture() }
    }

    func stop() async {
        let stream = queue.sync {
            stopped = true
            latest = nil
            defer { self.stream = nil }
            return self.stream
        }
        try? await stream?.stopCapture()
        queue.sync { encoder.finish() }
        if assertion != 0 { IOPMAssertionRelease(assertion) }
    }

    func windowOpened() { queue.async { self.encodeLatest() } }

    func refresh() {
        queue.async {
            self.latestIsPending = self.latest != nil
            self.encodeLatest()
        }
    }

    // On `queue`.
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !stopped, let image = sample.imageBuffer,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = info.first?[.status] as? Int, SCFrameStatus(rawValue: status) == .complete
        else { return }
        latest = Picture(image: image, time: sample.presentationTimeStamp)
        latestIsPending = true
        encodeLatest()
    }

    private func encodeLatest() {
        guard !stopped, latestIsPending, let latest, let admission = pump.admit() else { return }
        latestIsPending = false
        // The encoder wants rising timestamps, also when a picture is sent twice.
        let time = CMTimeMaximum(latest.time, lastEncodeTime + CMTime(value: 1, timescale: 1_000_000))
        lastEncodeTime = time
        let captured = latest.time.seconds
        encoder.encode(
            latest.image, time: time, keyframe: admission.keyframe, bitrate: admission.bitrate
        ) { [pump] picture in
            pump.finish(admission, captureTime: captured, picture)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Happens on display sleep and some space changes; try again for a while.
        Task {
            for _ in 0..<10 {
                try? await Task.sleep(for: .seconds(1))
                if self.queue.sync(execute: { self.stopped }) { return }
                if (try? await self.startStream()) != nil { return }
            }
            self.onFailure("Screen capture stopped: \(error.localizedDescription)")
        }
    }

    /// Wakes a sleeping display and keeps it on while someone is watching.
    private func keepDisplayAwake() {
        var activity = IOPMAssertionID(0)
        IOPMAssertionDeclareUserActivity("Skybert client connected" as CFString, kIOPMUserActiveRemote, &activity)
        IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Skybert client connected" as CFString, &assertion)
    }
}
