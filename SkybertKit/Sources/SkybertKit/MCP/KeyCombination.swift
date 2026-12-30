/// A shortcut as agents write it, such as "ctrl+shift+t" or "Return".
public struct KeyCombination: Sendable, Equatable {
    /// USB HID usages, in the order they go down.
    public var usages: [UInt16]

    public init?(_ text: String) {
        var names = text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "+" is also a key: "ctrl++" ends in two empty parts, and "+" alone is nothing else.
        if names.count >= 2, names.suffix(2) == ["", ""] { names.replaceSubrange((names.count - 2)..., with: ["+"]) }
        var usages: [UInt16] = []
        for (i, name) in names.enumerated() {
            if let modifier = Self.modifiers[name] {
                usages.append(KeyMap.usage(for: modifier))
            } else {
                // Only the last may be an ordinary key.
                guard i == names.count - 1 else { return nil }
                if let named = Self.named[name.filter { $0 != "_" && $0 != " " || name.count == 1 }] {
                    usages.append(named)
                } else if name.count == 1, let key = KeyMap.usage(typing: Character(name)) {
                    let shift = KeyMap.usage(for: .shift)
                    if key.shift, !usages.contains(shift) { usages.append(shift) }
                    usages.append(key.usage)
                } else {
                    return nil
                }
            }
        }
        guard !usages.isEmpty, Set(usages).count == usages.count else { return nil }
        self.usages = usages
    }

    static let modifiers: [String: KeyMap.Modifier] = [
        "ctrl": .control, "control": .control, "shift": .shift, "alt": .option, "option": .option, "opt": .option,
        "cmd": .command, "command": .command, "super": .command, "win": .command, "meta": .command,
    ]

    private static let named: [String: UInt16] = {
        var names: [String: UInt16] = [
            "return": KeyMap.returnKey, "enter": KeyMap.returnKey, "escape": KeyMap.escape, "esc": KeyMap.escape,
            "backspace": KeyMap.delete, "tab": KeyMap.tab, "space": 0x2C, "delete": 0x4C, "del": 0x4C,
            "insert": 0x49, "home": 0x4A, "pageup": 0x4B, "end": 0x4D, "pagedown": 0x4E,
            "right": KeyMap.right, "left": KeyMap.left, "down": KeyMap.down, "up": KeyMap.up,
            "capslock": KeyMap.capsLock, "printscreen": 0x46,
        ]
        for i in 1...12 { names["f\(i)"] = 0x39 + UInt16(i) }
        return names
    }()
}
