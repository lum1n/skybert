import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SkybertKit

/// Posts a client's input as if it came from this Mac's own keyboard and mouse.
/// Runs on the main queue: keyboard layouts may only be read there.
@MainActor
final class InputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var position = CGPoint.zero
    private var buttons: Set<PointerButton> = []
    private var modifiers: Set<UInt16> = []
    private var capsLock = false
    private var layout: KeyLayout?
    /// When we last moved the pointer, so our own movement isn't reported back.
    private(set) var lastMove = 0.0

    func apply(_ event: InputEvent, display: CGDirectDisplayID) {
        switch event {
        case .pointer(let x, let y): move(x: x, y: y, display: display)
        case .button(let button, let down, let clicks): press(button, down: down, clicks: clicks)
        case .scroll(let dx, let dy): scroll(dx: dx, dy: dy)
        case .key(let usage, let down): key(usage, down: down)
        case .text(let text): type(text)
        }
    }

    private func move(x: Double, y: Double, display: CGDirectDisplayID) {
        let bounds = CGDisplayBounds(display)
        guard x.isFinite, y.isFinite, !bounds.isEmpty else { return }
        position = CGPoint(
            x: bounds.minX + min(max(x, 0), bounds.width - 1), y: bounds.minY + min(max(y, 0), bounds.height - 1))
        lastMove = MonotonicClock.now
        // Apps only see a drag if the events say so.
        let (type, button): (CGEventType, CGMouseButton) =
            buttons.contains(.left) ? (.leftMouseDragged, .left)
            : buttons.contains(.right) ? (.rightMouseDragged, .right)
            : buttons.contains(.middle) ? (.otherMouseDragged, .center) : (.mouseMoved, .left)
        post(CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: position, mouseButton: button))
    }

    private func press(_ button: PointerButton, down: Bool, clicks: Int) {
        if down { buttons.insert(button) } else { buttons.remove(button) }
        let (type, which): (CGEventType, CGMouseButton) =
            switch button {
            case .left: (down ? .leftMouseDown : .leftMouseUp, .left)
            case .right: (down ? .rightMouseDown : .rightMouseUp, .right)
            case .middle: (down ? .otherMouseDown : .otherMouseUp, .center)
            }
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: position, mouseButton: which)
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(min(max(clicks, 1), 3)))
        post(event)
    }

    private func scroll(dx: Double, dy: Double) {
        guard dx.isFinite, dy.isFinite else { return }
        func wheel(_ value: Double) -> Int32 { Int32(min(max(value, -10_000), 10_000).rounded()) }
        post(CGEvent(
            scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: wheel(dy), wheel2: wheel(dx), wheel3: 0))
    }

    private var flags: CGEventFlags {
        var flags: CGEventFlags = capsLock ? .maskAlphaShift : []
        for usage in modifiers {
            switch KeyMap.modifier(for: usage) {
            case .control: flags.insert(.maskControl)
            case .shift: flags.insert(.maskShift)
            case .option: flags.insert(.maskAlternate)
            case .command: flags.insert(.maskCommand)
            case nil: break
            }
        }
        return flags
    }

    private func key(_ usage: UInt16, down: Bool) {
        let iso = KBGetLayoutType(Int16(LMGetKbdType())) == kKeyboardISO
        guard let code = KeyMap.virtualKey(for: usage, iso: iso) else { return }
        if usage == KeyMap.capsLock {
            guard down else { return }
            capsLock.toggle()
        } else if KeyMap.modifier(for: usage) != nil {
            if down { modifiers.insert(usage) } else { modifiers.remove(usage) }
        }
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        if usage == KeyMap.capsLock || KeyMap.modifier(for: usage) != nil { event?.type = .flagsChanged }
        // Arrow and function keys carry flags of their own; keep those.
        event?.flags = (event?.flags ?? []).subtracting(Self.modifierFlags).union(flags)
        post(event)
    }

    private static let modifierFlags: CGEventFlags = [
        .maskControl, .maskShift, .maskAlternate, .maskCommand, .maskAlphaShift,
    ]

    /// Types text with real key presses where the layout has them, since password fields may ignore
    /// events that only carry a string, and with string events for everything else.
    private func type(_ text: String) {
        let layout = currentLayout()
        for character in text {
            if character == "\n" || character == "\r\n" {
                tap(CGKeyCode(kVK_Return), flags: [])
            } else if character == "\t" {
                tap(CGKeyCode(kVK_Tab), flags: [])
            } else if let stroke = layout?.strokes[String(character)] {
                tap(stroke.key, flags: stroke.flags, text: String(character))
            } else {
                tap(0, flags: [], text: String(character))
            }
        }
    }

    private func tap(_ key: CGKeyCode, flags: CGEventFlags, text: String? = nil) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = flags
            if let text {
                let units = Array(text.utf16)
                event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            post(event)
        }
    }

    private func currentLayout() -> KeyLayout? {
        guard let input = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
        let id = TISGetInputSourceProperty(input, kTISPropertyInputSourceID)
            .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? ""
        if layout?.id != id { layout = KeyLayout(id: id, input: input) }
        return layout
    }

    private func post(_ event: CGEvent?) { event?.post(tap: .cghidEventTap) }
}

/// The characters each key types on a keyboard layout.
struct KeyLayout {
    struct Stroke {
        let key: CGKeyCode
        let flags: CGEventFlags
    }

    let id: String
    private(set) var strokes: [String: Stroke] = [:]

    init?(id: String, input: TISInputSource) {
        self.id = id
        guard let property = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        // Plainest first, so a character reachable two ways uses the fewest modifiers.
        let combinations: [(state: Int, flags: CGEventFlags)] = [
            (0, []), (shiftKey, .maskShift), (optionKey, .maskAlternate),
            (shiftKey | optionKey, [.maskShift, .maskAlternate]),
        ]
        data.withUnsafeBytes { bytes in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            for (state, flags) in combinations {
                // The main block; the keypad types the same characters.
                for key in UInt16(0)..<51 {
                    var dead: UInt32 = 0
                    var length = 0
                    var units = [UniChar](repeating: 0, count: 4)
                    let status = UCKeyTranslate(
                        layout, key, UInt16(kUCKeyActionDown), UInt32(state >> 8) & 0xFF, UInt32(LMGetKbdType()),
                        0, &dead, units.count, &length, &units)
                    // Dead keys would need a second press.
                    guard status == noErr, dead == 0, length > 0 else { continue }
                    let text = String(utf16CodeUnits: units, count: length)
                    if strokes[text] == nil { strokes[text] = Stroke(key: key, flags: flags) }
                }
            }
        }
    }
}
