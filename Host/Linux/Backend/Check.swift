import CSkybert
import Foundation
import SkybertKit

/// What this session allows, for `skybert check`: its displays, and which encoders take a picture of them.
public enum Check {
    public static func run() async -> (report: String, passed: Bool) {
        var lines: [String] = []
        var passed = true
        let displays: [DisplayInfo]
        do {
            displays = try await LinuxBackend().displays()
        } catch {
            return ("Desktop: \(error.localizedDescription)\n", false)
        }
        lines.append("Desktop: can be controlled")
        if displays.isEmpty {
            lines.append("No displays")
            passed = false
        }
        for display in displays {
            let size = "\(Int(display.width))×\(Int(display.height)) at \(display.scale.formatted())x"
            do {
                lines.append("\(display.name): \(size), \(try encoders(for: display))")
            } catch {
                lines.append("\(display.name): \(size), \(error.localizedDescription)")
                passed = false
            }
        }
        return (lines.joined(separator: "\n") + "\n", passed)
    }

    private static func encoders(for display: DisplayInfo) throws -> String {
        let socket = try WaylandSession.socket()
        let capture = try withError { sky_capture_open(socket, display.name, 60, $0) }
        defer { sky_capture_close(capture) }
        var picture = sky_picture()
        guard sky_capture_next(capture, &picture) == SKY_CAPTURE_PICTURE else {
            throw LinuxError("can't be captured")
        }
        var failure: Error?
        let names = [VideoCodec.hevc, .h264].compactMap { codec -> String? in
            do {
                let encoder = try Encoder(picture, display: display, codec: codec, settings: VideoSettings())
                let start = MonotonicClock.now
                guard let encoded = encoder.encode(picture, keyframe: true, bitrate: 8_000_000) else {
                    throw LinuxError("\(encoder.name) produced nothing")
                }
                let time = Int((MonotonicClock.now - start) * 1000)
                return "\(encoder.name) (\(encoded.data.count / 1000) kB in \(time) ms)"
            } catch {
                failure = failure ?? error
                return nil
            }
        }
        guard !names.isEmpty else { throw failure ?? LinuxError("no encoder") }
        return names.joined(separator: ", ")
    }
}
