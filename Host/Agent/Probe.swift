import AppKit
import ScreenCaptureKit
import SkybertKit

/// Finds out what this session allows: run by scripts/probe-login-window.sh to learn whether the
/// login window can be captured and controlled at all. Changes nothing but the pointer position.
public enum Probe {
    public static func run() async -> String {
        var lines = ["skybert probe \(Date().formatted(.iso8601))"]
        func report(_ name: String, _ value: Any) { lines.append("\(name): \(value)") }
        report("macOS", ProcessInfo.processInfo.operatingSystemVersionString)
        report("uid", getuid())
        report("session", CGSessionCopyCurrentDictionary().map { "\($0 as NSDictionary)" } ?? "none")
        report("permissions", AgentPermissions.current)
        report("post event access", CGPreflightPostEventAccess())

        let backend = await MacBackend()
        do {
            let displays = try await backend.displays()
            report("displays", displays)
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            report("ScreenCaptureKit displays", content.displays.map(\.displayID))
            if let display = content.displays.first {
                let configuration = SCStreamConfiguration()
                configuration.width = display.width
                configuration.height = display.height
                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration)
                report("screenshot", "\(image.width)x\(image.height), \(distinctColors(image)) colours (1 means blank)")
            }
        } catch {
            report("ScreenCaptureKit", "refused: \(error)")
        }

        if let id = try? await backend.displays().first?.id, let before = CGEvent(source: nil)?.location {
            backend.input(.pointer(x: 100, y: 100), display: id)
            try? await Task.sleep(for: .milliseconds(300))
            let after = CGEvent(source: nil)?.location ?? .zero
            let bounds = CGDisplayBounds(id)
            let moved = abs(after.x - bounds.minX - 100) < 2 && abs(after.y - bounds.minY - 100) < 2
            report("pointer", "\(before) -> \(after): \(moved ? "input works" : "input refused")")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func distinctColors(_ image: CGImage) -> Int {
        guard let data = image.dataProvider?.data as Data? else { return 0 }
        var colors = Set<UInt32>()
        for offset in stride(from: 0, to: data.count - 4, by: 4 * 997) {
            colors.insert(data[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) })
        }
        return colors.count
    }
}
