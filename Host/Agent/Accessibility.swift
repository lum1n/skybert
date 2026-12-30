import AppKit
import ApplicationServices
import SkybertKit

/// Something an app describes to assistive programs.
struct Accessible: Hashable, @unchecked Sendable {
    let element: AXUIElement
    static func == (a: Accessible, b: Accessible) -> Bool { CFEqual(a.element, b.element) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
}

/// What apps tell VoiceOver. Needs the Accessibility permission, which input needs too.
final class Accessibility: AccessibleTree {
    private let input: (InputEvent) -> Void
    private let front = NSWorkspace.shared.frontmostApplication
    private var readable: Set<pid_t> = []

    init(input: @escaping (InputEvent) -> Void) { self.input = input }

    private static let containers: Set = [
        kAXGroupRole, kAXScrollAreaRole, kAXSplitGroupRole, kAXLayoutAreaRole, kAXLayoutItemRole, kAXUnknownRole,
        kAXSplitterRole, kAXImageRole, kAXRowRole, kAXCellRole, kAXColumnRole, "AXWebArea", "AXSection",
    ]
    private static let skipped: Set = [kAXScrollBarRole, kAXMenuBarRole]
    private static let editable: Set = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"]

    private func get(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }
    private func string(_ element: AXUIElement, _ attribute: String) -> String { get(element, attribute) as? String ?? "" }
    private func flag(_ element: AXUIElement, _ attribute: String) -> Bool? { get(element, attribute) as? Bool }
    private func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        get(element, attribute) as? [AXUIElement] ?? []
    }
    private func same(_ a: AXUIElement, _ b: CFTypeRef?) -> Bool { b.map { CFEqual(a, $0) } ?? false }

    func windows() throws -> [(handle: Accessible, app: String, title: String, isActive: Bool)] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited }.flatMap { app -> [(Accessible, String, String, Bool)] in
            let element = AXUIElementCreateApplication(app.processIdentifier)
            // An app that takes longer hangs.
            AXUIElementSetMessagingTimeout(element, 1)
            // Electron apps and Chromium only describe themselves after one of these.
            AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            let focused = get(element, kAXFocusedWindowAttribute)
            let isFront = app.processIdentifier == front?.processIdentifier
            return elements(element, kAXWindowsAttribute).compactMap { window in
                guard flag(window, kAXMinimizedAttribute) != true else { return nil }
                readable.insert(app.processIdentifier)
                return (
                    Accessible(element: window), app.localizedName ?? "", string(window, kAXTitleAttribute),
                    isFront && same(window, focused))
            }
        }
    }

    func unreadable() -> String? {
        guard let front, !readable.contains(front.processIdentifier) else { return nil }
        return front.localizedName
    }

    func node(_ handle: Accessible) -> AccessibleNode<Accessible>? {
        let element = handle.element
        AXUIElementSetMessagingTimeout(element, 1)
        let kind = string(element, kAXRoleAttribute)
        guard !kind.isEmpty else { return nil }
        let subrole = string(element, kAXSubroleAttribute)
        let isSecret = subrole == kAXSecureTextFieldSubrole
        let isEditable = Self.editable.contains(kind)
        let isText = kind == kAXStaticTextRole
        var name = string(element, kAXTitleAttribute)
        if name.isEmpty { name = string(element, kAXDescriptionAttribute) }
        if name.isEmpty, let label = get(element, kAXTitleUIElementAttribute), CFGetTypeID(label) == AXUIElementGetTypeID() {
            name = string(label as! AXUIElement, kAXValueAttribute)
        }
        var value = ""
        var states: [String] = []
        if isSecret {
            states.append("content hidden")
        } else if let content = get(element, kAXValueAttribute) {
            if let text = content as? String {
                value = text
            } else if let number = content as? NSNumber {
                switch kind {
                case kAXCheckBoxRole, kAXRadioButtonRole: states.append(number.intValue == 0 ? "not checked" : "checked")
                case kAXSliderRole, kAXIncrementorRole, kAXProgressIndicatorRole, kAXLevelIndicatorRole:
                    value = number.doubleValue.formatted()
                default: break
                }
            }
        }
        if flag(element, kAXSelectedAttribute) == true { states.append("selected") }
        if let isExpanded = flag(element, kAXExpandedAttribute) { states.append(isExpanded ? "expanded" : "collapsed") }
        if flag(element, kAXFocusedAttribute) == true { states.append("focused") }
        if flag(element, kAXEnabledAttribute) == false { states.append("disabled") }
        if isEditable { states.append("editable") }
        let isHidden = Self.skipped.contains(kind)
        // Long lists only bring what can be seen.
        var children = isHidden ? [] : elements(element, kAXVisibleRowsAttribute)
        if children.isEmpty, !isHidden { children = elements(element, kAXChildrenAttribute) }
        return AccessibleNode(
            role: Self.role(isSecret ? "password field" : kind), name: name, value: value, states: states,
            isContainer: Self.containers.contains(kind), isPlainText: isText, isHidden: isHidden,
            children: children.map(Accessible.init))
    }

    /// "AXPopUpButton" as "pop up button".
    private static func role(_ kind: String) -> String {
        guard kind.hasPrefix("AX") else { return kind }
        return kind.dropFirst(2).reduce(into: "") { text, c in
            if c.isUppercase, !text.isEmpty { text += " " }
            text += c.lowercased()
        }
    }

    private static func failure(_ message: String) -> Error {
        CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: message])
    }

    func act(_ action: ElementAction, on handle: Accessible, in window: Accessible) throws {
        let element = handle.element
        let kind = string(element, kAXRoleAttribute)
        switch action {
        case .press where handle == window:
            var pid: pid_t = 0
            guard AXUIElementPerformAction(element, kAXRaiseAction as CFString) == .success,
                  AXUIElementGetPid(element, &pid) == .success,
                  NSRunningApplication(processIdentifier: pid)?.activate() == true
            else { throw Self.failure("That window can't be brought to the front.") }
        case .press where Self.editable.contains(kind):
            guard focus(element) else {
                throw Self.failure("That field can't be given the keyboard this way. Use set_text, or click on it in a screenshot.")
            }
        case .press:
            guard AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else {
                throw Self.failure("That can't be pressed this way. Click on it in a screenshot instead.")
            }
        case .setText(let text):
            guard Self.editable.contains(kind) else { throw Self.failure("That isn't a text field that can be changed.") }
            try set(text, on: element, in: window.element)
        }
    }

    private func focus(_ element: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    private func set(_ text: String, on element: AXUIElement, in window: AXUIElement) throws {
        let isSecret = string(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole
        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue,
           AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString) == .success,
           isSecret || string(element, kAXValueAttribute) == text { return }

        // As a person would. The keys go wherever the keyboard is, so be sure first.
        _ = focus(element)
        try wait(1, or: "That field didn't take the keyboard. Its window may not be in front.") {
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            else { return false }
            let app = AXUIElementCreateApplication(pid)
            return self.same(window, self.get(app, kAXFocusedWindowAttribute))
                && self.same(element, self.get(app, kAXFocusedUIElementAttribute))
        }
        let command = KeyMap.usage(for: .command)
        for (usage, down) in [(command, true), (0x04, true), (0x04, false), (command, false)] {
            input(.key(usage: usage, down: down))
        }
        if text.isEmpty {
            for down in [true, false] { input(.key(usage: KeyMap.delete, down: down)) }
        } else {
            input(.text(text))
        }
        if isSecret { return Thread.sleep(forTimeInterval: 0.2) }
        try wait(2, or: "The text was typed, but the field shows something else. Read the screen again.") {
            self.string(element, kAXValueAttribute) == text
        }
    }

    private func wait(_ seconds: Double, or message: String, until condition: () -> Bool) throws {
        let deadline = MonotonicClock.now + seconds
        while !condition() {
            guard MonotonicClock.now < deadline else { throw Self.failure(message) }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
}
