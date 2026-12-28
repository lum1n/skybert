import SkybertKit
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// What differs between an iPad and a Mac for a session.
@MainActor
enum Device {
    #if canImport(UIKit)
    /// In pixels.
    static var screenSize: CGSize { UIScreen.main.nativeBounds.size }
    static var copiedText: String? { UIPasteboard.general.string }
    static func copy(_ text: String) { UIPasteboard.general.string = text }
    #else
    static var screenSize: CGSize {
        guard let screen = NSScreen.main else { return CGSize(width: 1920, height: 1080) }
        return screen.convertRectToBacking(screen.frame).size
    }
    static var copiedText: String? { NSPasteboard.general.string(forType: .string) }
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Goes up whenever something is copied.
    static var clipboardChange: Int { NSPasteboard.general.changeCount }

    /// The copied text, unless a password manager marked it as secret (nspasteboard.org).
    static var shareableText: String? {
        let board = NSPasteboard.general
        let secret = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"]
        guard board.types?.contains(where: { secret.contains($0.rawValue) }) != true else { return nil }
        return board.string(forType: .string)
    }
    #endif
}
