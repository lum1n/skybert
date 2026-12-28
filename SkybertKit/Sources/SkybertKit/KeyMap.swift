/// USB HID keyboard usages (what iOS reports) to macOS and Linux key codes.
public enum KeyMap {
    public enum Modifier: CaseIterable, Sendable { case control, shift, option, command }

    public static func modifier(for usage: UInt16) -> Modifier? {
        switch usage {
        case 0xE0, 0xE4: .control
        case 0xE1, 0xE5: .shift
        case 0xE2, 0xE6: .option
        case 0xE3, 0xE7: .command
        default: nil
        }
    }

    /// The left-hand key for a modifier.
    public static func usage(for modifier: Modifier) -> UInt16 {
        switch modifier {
        case .control: 0xE0
        case .shift: 0xE1
        case .option: 0xE2
        case .command: 0xE3
        }
    }

    public static let returnKey: UInt16 = 0x28
    public static let escape: UInt16 = 0x29
    public static let delete: UInt16 = 0x2A
    public static let tab: UInt16 = 0x2B
    public static let capsLock: UInt16 = 0x39
    public static let right: UInt16 = 0x4F
    public static let left: UInt16 = 0x50
    public static let down: UInt16 = 0x51
    public static let up: UInt16 = 0x52

    /// The key that types `character` on a US layout, for shortcuts from the on-screen keyboard.
    public static func usage(typing character: Character) -> (usage: UInt16, shift: Bool)? {
        guard let ascii = character.asciiValue else { return nil }
        switch character {
        case "a"..."z": return (UInt16(ascii - 97) + 0x04, false)
        case "A"..."Z": return (UInt16(ascii - 65) + 0x04, true)
        case "1"..."9": return (UInt16(ascii - 49) + 0x1E, false)
        case "0": return (0x27, false)
        case "\n", "\r": return (returnKey, false)
        case "\t": return (tab, false)
        case " ": return (0x2C, false)
        default:
            if let i = plain.firstIndex(of: character) { return (symbolUsages[i], false) }
            if let i = shifted.firstIndex(of: character) { return (symbolUsages[i], true) }
            if let i = Array("!@#$%^&*()").firstIndex(of: character) { return (UInt16(i) + 0x1E, true) }
            return nil
        }
    }

    private static let plain = Array("-=[]\\;'`,./")
    private static let shifted = Array("_+{}|:\"~<>?")
    private static let symbolUsages: [UInt16] = [
        0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38,
    ]

    /// On keyboards with the European (ISO) shape, macOS swaps the codes of the key below Escape and
    /// the one beside the left Shift.
    public static func virtualKey(for usage: UInt16, iso: Bool = false) -> UInt16? {
        table[iso ? swapped(usage) : usage]
    }

    public static func usage(forVirtualKey key: UInt16, iso: Bool = false) -> UInt16? {
        inverse[key].map { iso ? swapped($0) : $0 }
    }

    private static func swapped(_ usage: UInt16) -> UInt16 {
        switch usage {
        case 0x35: 0x64
        case 0x64: 0x35
        default: usage
        }
    }

    /// Of two usages for the same key, the common one, which comes first.
    private static let inverse = Dictionary(table.map { ($1, $0) }, uniquingKeysWith: min)

    private static let table: [UInt16: UInt16] = [
        // a-z
        0x04: 0, 0x05: 11, 0x06: 8, 0x07: 2, 0x08: 14, 0x09: 3, 0x0A: 5, 0x0B: 4, 0x0C: 34, 0x0D: 38,
        0x0E: 40, 0x0F: 37, 0x10: 46, 0x11: 45, 0x12: 31, 0x13: 35, 0x14: 12, 0x15: 15, 0x16: 1, 0x17: 17,
        0x18: 32, 0x19: 9, 0x1A: 13, 0x1B: 7, 0x1C: 16, 0x1D: 6,
        // 1-9, 0
        0x1E: 18, 0x1F: 19, 0x20: 20, 0x21: 21, 0x22: 23, 0x23: 22, 0x24: 26, 0x25: 28, 0x26: 25, 0x27: 29,
        // return, escape, delete, tab, space
        0x28: 36, 0x29: 53, 0x2A: 51, 0x2B: 48, 0x2C: 49,
        // - = [ ] \ (non-US #) ; ' ` , . /
        0x2D: 27, 0x2E: 24, 0x2F: 33, 0x30: 30, 0x31: 42, 0x32: 42, 0x33: 41, 0x34: 39, 0x35: 50, 0x36: 43,
        0x37: 47, 0x38: 44,
        0x39: 57,
        // F1-F12
        0x3A: 122, 0x3B: 120, 0x3C: 99, 0x3D: 118, 0x3E: 96, 0x3F: 97, 0x40: 98, 0x41: 100, 0x42: 101,
        0x43: 109, 0x44: 103, 0x45: 111,
        // F13-F15 (print screen, scroll lock, pause)
        0x46: 105, 0x47: 107, 0x48: 113,
        // insert (help), home, page up, forward delete, end, page down
        0x49: 114, 0x4A: 115, 0x4B: 116, 0x4C: 117, 0x4D: 119, 0x4E: 121,
        0x4F: 124, 0x50: 123, 0x51: 125, 0x52: 126,
        // keypad: clear / * - + enter 1-9 0 .
        0x53: 71, 0x54: 75, 0x55: 67, 0x56: 78, 0x57: 69, 0x58: 76, 0x59: 83, 0x5A: 84, 0x5B: 85, 0x5C: 86,
        0x5D: 87, 0x5E: 88, 0x5F: 89, 0x60: 91, 0x61: 92, 0x62: 82, 0x63: 65,
        // the extra ISO key beside left shift, keypad =
        0x64: 10, 0x67: 81,
        // F16-F19
        0x6B: 106, 0x6C: 64, 0x6D: 79, 0x6E: 80,
        // control, shift, option, command; left then right
        0xE0: 59, 0xE1: 56, 0xE2: 58, 0xE3: 55, 0xE4: 62, 0xE5: 60, 0xE6: 61, 0xE7: 54,
    ]

    /// Linux's code for a key (linux/input-event-codes.h), by its place on the keyboard as well.
    public static func evdevKey(for usage: UInt16) -> UInt16? { evdevTable[usage] }

    private static let evdevTable: [UInt16: UInt16] = [
        // a-z
        0x04: 30, 0x05: 48, 0x06: 46, 0x07: 32, 0x08: 18, 0x09: 33, 0x0A: 34, 0x0B: 35, 0x0C: 23, 0x0D: 36, 0x0E: 37, 0x0F: 38, 0x10: 50,
        0x11: 49, 0x12: 24, 0x13: 25, 0x14: 16, 0x15: 19, 0x16: 31, 0x17: 20, 0x18: 22, 0x19: 47, 0x1A: 17, 0x1B: 45, 0x1C: 21, 0x1D: 44,
        // 1-9, 0
        0x1E: 2, 0x1F: 3, 0x20: 4, 0x21: 5, 0x22: 6, 0x23: 7, 0x24: 8, 0x25: 9, 0x26: 10, 0x27: 11,
        // return, escape, backspace, tab, space
        0x28: 28, 0x29: 1, 0x2A: 14, 0x2B: 15, 0x2C: 57,
        // - = [ ] \ (non-US #) ; ' ` , . /
        0x2D: 12, 0x2E: 13, 0x2F: 26, 0x30: 27, 0x31: 43, 0x32: 43, 0x33: 39, 0x34: 40, 0x35: 41, 0x36: 51, 0x37: 52, 0x38: 53,
        0x39: 58,
        // F1-F12
        0x3A: 59, 0x3B: 60, 0x3C: 61, 0x3D: 62, 0x3E: 63, 0x3F: 64, 0x40: 65, 0x41: 66, 0x42: 67, 0x43: 68, 0x44: 87, 0x45: 88,
        // print screen, scroll lock, pause
        0x46: 99, 0x47: 70, 0x48: 119,
        // insert, home, page up, delete, end, page down
        0x49: 110, 0x4A: 102, 0x4B: 104, 0x4C: 111, 0x4D: 107, 0x4E: 109,
        // right, left, down, up
        0x4F: 106, 0x50: 105, 0x51: 108, 0x52: 103,
        // keypad: num lock / * - + enter
        0x53: 69, 0x54: 98, 0x55: 55, 0x56: 74, 0x57: 78, 0x58: 96,
        // keypad: 1-9 0 .
        0x59: 79, 0x5A: 80, 0x5B: 81, 0x5C: 75, 0x5D: 76, 0x5E: 77, 0x5F: 71, 0x60: 72, 0x61: 73, 0x62: 82, 0x63: 83,
        // the extra ISO key beside left shift, menu, keypad =
        0x64: 86, 0x65: 127, 0x67: 117,
        // F13-F24
        0x68: 183, 0x69: 184, 0x6A: 185, 0x6B: 186, 0x6C: 187, 0x6D: 188, 0x6E: 189, 0x6F: 190, 0x70: 191, 0x71: 192, 0x72: 193, 0x73: 194,
        // control, shift, alt, super; left then right
        0xE0: 29, 0xE1: 42, 0xE2: 56, 0xE3: 125, 0xE4: 97, 0xE5: 54, 0xE6: 100, 0xE7: 126,
    ]
}

/// What a client holds down, so it can be let go when the client disappears.
public struct HeldInputs: Sendable {
    public private(set) var keys: Set<UInt16> = []
    public private(set) var buttons: Set<PointerButton> = []

    public init() {}

    public mutating func note(_ event: InputEvent) {
        switch event {
        case .key(let usage, true): keys.insert(usage)
        case .key(let usage, false): keys.remove(usage)
        case .button(let button, true, _): buttons.insert(button)
        case .button(let button, false, _): buttons.remove(button)
        default: break
        }
    }

    /// macOS only says that some modifier changed. `isActive` tells whether any key of its kind is
    /// down now, which also corrects what was missed while another app had the keyboard.
    public mutating func modifierChanged(_ usage: UInt16, isActive: Bool) -> [InputEvent] {
        guard let kind = KeyMap.modifier(for: usage) else { return [] }
        var events: [InputEvent] = []
        if !isActive {
            events = keys.filter { KeyMap.modifier(for: $0) == kind }.sorted().map { .key(usage: $0, down: false) }
        } else {
            events = [.key(usage: usage, down: !keys.contains(usage))]
        }
        events.forEach { note($0) }
        return events
    }

    /// The events that release everything; ordinary keys go before modifiers.
    public mutating func releaseAll() -> [InputEvent] {
        let order = keys.sorted { (KeyMap.modifier(for: $0) == nil ? 0 : 1, $0) < (KeyMap.modifier(for: $1) == nil ? 0 : 1, $1) }
        let events = buttons.map { InputEvent.button($0, down: false, clicks: 1) }
            + order.map { InputEvent.key(usage: $0, down: false) }
        keys = []
        buttons = []
        return events
    }
}
