import CSkybert
import Foundation
import SkybertKit

/// One picture of a display, for agents.
enum Still {
    /// A compositor may never deliver, for example while the display is off.
    static let timeout = 5.0

    /// Blocks until the compositor has delivered.
    static func capture(_ display: DisplayInfo, region: ScreenRegion?, maxSide: Int) throws -> Screenshot {
        let socket = try WaylandSession.socket()
        let capture = try withError { sky_capture_open(socket, display.name, 60, $0) }
        let open = Locked<OpaquePointer?>(capture)
        defer {
            // Nobody may wake it once it is gone.
            open.withLock { $0 = nil }
            sky_capture_close(capture)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
            open.withLock { if let capture = $0 { sky_capture_wake(capture) } }
        }
        var picture = sky_picture()
        switch sky_capture_next(capture, &picture) {
        case SKY_CAPTURE_PICTURE: break
        case SKY_CAPTURE_WOKEN: throw LinuxError("The display \(display.name) shows nothing right now; it may be off.")
        default: throw LinuxError("The display \(display.name) can't be captured.")
        }
        guard let layout = ScreenshotLayout(
            display: display, pixelWidth: Int(picture.width), pixelHeight: Int(picture.height), region: region,
            maxSide: maxSide)
        else { throw LinuxError("That region isn't on the display.") }
        var size = 0
        guard let png = sky_picture_png(
            &picture, Int32(layout.x), Int32(layout.y), Int32(layout.width), Int32(layout.height),
            Int32(layout.outputWidth), Int32(layout.outputHeight), &size)
        else { throw LinuxError("The screenshot couldn't be made.") }
        defer { free(png) }
        return Screenshot(png: Data(bytes: png, count: size), width: layout.outputWidth, height: layout.outputHeight)
    }
}
