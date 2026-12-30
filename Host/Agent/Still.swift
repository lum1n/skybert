import Foundation
import IOKit.pwr_mgt
import ImageIO
import ScreenCaptureKit
import SkybertKit
import UniformTypeIdentifiers

/// One picture of a display, for agents.
enum Still {
    static func capture(_ display: DisplayInfo, region: ScreenRegion?, maxSide: Int) async throws -> Screenshot {
        wakeDisplay()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let target = content.displays.first(where: { $0.displayID == display.id }) else {
            throw failure("The display is gone.")
        }
        guard let layout = ScreenshotLayout(
            display: display, pixelWidth: Int((display.width * display.scale).rounded()),
            pixelHeight: Int((display.height * display.scale).rounded()), region: region, maxSide: maxSide)
        else { throw failure("That region isn't on the display.") }
        let configuration = SCStreamConfiguration()
        // In points, unlike the output.
        configuration.sourceRect = CGRect(
            x: Double(layout.x) / display.scale, y: Double(layout.y) / display.scale,
            width: Double(layout.width) / display.scale, height: Double(layout.height) / display.scale)
        configuration.width = layout.outputWidth
        configuration.height = layout.outputHeight
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: target, excludingWindows: []), configuration: configuration)
        let png = NSMutableData()
        guard let file = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            throw failure("The screenshot couldn't be made.")
        }
        CGImageDestinationAddImage(file, image, nil)
        guard CGImageDestinationFinalize(file) else { throw failure("The screenshot couldn't be made.") }
        return Screenshot(png: png as Data, width: image.width, height: image.height)
    }

    private static func wakeDisplay() {
        var activity = IOPMAssertionID(0)
        IOPMAssertionDeclareUserActivity("Skybert agent" as CFString, kIOPMUserActiveRemote, &activity)
    }

    private static func failure(_ message: String) -> Error {
        CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
