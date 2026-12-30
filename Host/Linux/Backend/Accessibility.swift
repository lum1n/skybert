import CSkybert
import Foundation
import SkybertKit

/// Something an app describes over AT-SPI.
struct Accessible: Hashable, @unchecked Sendable {
    let bus: String
    let path: String

    init(_ reference: sky_accessible) {
        func string<T>(_ bytes: T) -> String {
            withUnsafeBytes(of: bytes) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        bus = string(reference.bus)
        path = string(reference.path)
    }

    var reference: sky_accessible {
        var out = sky_accessible()
        func copy<T>(_ text: String, _ bytes: inout T) {
            withUnsafeMutableBytes(of: &bytes) { $0.dropLast().copyBytes(from: text.utf8.prefix($0.count - 1)) }
        }
        copy(bus, &out.bus)
        copy(path, &out.path)
        return out
    }
}

/// What apps tell screen readers. Made anew for each request, so a restarted bus does no harm.
final class Accessibility: AccessibleTree {
    private let connection: OpaquePointer
    private let input: (InputEvent) -> Void

    init(input: @escaping (InputEvent) -> Void) throws {
        self.input = input
        connection = try withError { sky_accessibility_open($0) }
    }
    deinit { sky_accessibility_close(connection) }

    /// AtspiStateType.
    private enum State: UInt64 {
        case active = 1, checked = 4, editable = 7, expandable = 9, expanded = 10, focused = 12, pressed = 20
        case selected = 23, sensitive = 24, showing = 25, enabled = 8, checkable = 41
    }

    private static let containers: Set = [
        "panel", "filler", "section", "grouping", "scroll pane", "viewport", "unknown", "generic", "redundant object",
        "layered pane", "split pane", "form", "application", "root pane", "glass pane", "internal frame", "separator",
        "paragraph", "block quote", "landmark", "article", "document web", "document frame", "image", "icon", "table row",
    ]
    private static let plainText: Set = ["static", "text leaf", "label", "text", "inline text box"]
    private static let skipped: Set = ["scroll bar"]

    private func children(_ handle: Accessible, limit: Int = 2000) -> [Accessible] {
        var reference = handle.reference
        var found = [sky_accessible](repeating: sky_accessible(), count: limit)
        let count = sky_accessible_children(connection, &reference, &found, Int32(limit))
        return found.prefix(max(0, Int(count))).map(Accessible.init)
    }

    private func describe(_ handle: Accessible, content: Bool) -> (info: sky_accessible_info, name: String, text: String)? {
        var reference = handle.reference
        var info = sky_accessible_info()
        guard sky_accessible_describe(connection, &reference, &info) else { return nil }
        if content { sky_accessible_content(connection, &reference, &info) }
        defer { sky_accessible_free(&info) }
        return (info, info.name.map { String(cString: $0) } ?? "", info.text.map { String(cString: $0) } ?? "")
    }

    /// Not every toolkit says that a field is for a password.
    private static func isMasked(_ text: String) -> Bool { !text.isEmpty && text.allSatisfy { "•●".contains($0) } }

    private func has(_ state: State, _ info: sky_accessible_info) -> Bool { info.states >> state.rawValue & 1 == 1 }

    private static func role(_ info: sky_accessible_info) -> String {
        string(info.role)
    }

    /// What the compositor says, which goes before what apps say. Nil if it says nothing.
    private lazy var toplevels = readToplevels()

    private func readToplevels() -> [(title: String, app: String, isActive: Bool)]? {
        guard let socket = try? WaylandSession.socket() else { return nil }
        var found = [sky_toplevel](repeating: sky_toplevel(), count: 128)
        let count = sky_toplevels(socket, &found, 128)
        guard count >= 0 else { return nil }
        return found.prefix(Int(count)).map { (Self.string($0.title), Self.string($0.app), $0.active) }
    }
    /// Titles of the windows apps describe.
    private var readable: Set<String> = []

    private static func string<T>(_ bytes: T) -> String {
        withUnsafeBytes(of: bytes) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    func unreadable() -> String? {
        guard let front = toplevels?.first(where: \.isActive), !readable.contains(front.title) else { return nil }
        return front.title.isEmpty ? front.app : "\(front.title) (\(front.app))"
    }

    private func isActive(_ title: String, _ info: sky_accessible_info) -> Bool {
        toplevels.map { $0.contains { $0.isActive && $0.title == title } } ?? has(.active, info)
    }

    func windows() throws -> [(handle: Accessible, app: String, title: String, isActive: Bool)] {
        var root = sky_accessible()
        sky_accessibility_root(&root)
        return children(Accessible(root)).flatMap { app -> [(Accessible, String, String, Bool)] in
            guard let name = describe(app, content: false)?.name else { return [] }
            return children(app).compactMap { window in
                guard let found = describe(window, content: false), has(.showing, found.info) else { return nil }
                readable.insert(found.name)
                return (window, name, found.name, isActive(found.name, found.info))
            }
        }
    }

    func node(_ handle: Accessible) -> AccessibleNode<Accessible>? {
        guard let (info, name, text) = describe(handle, content: true) else { return nil }
        let role = Self.role(info)
        let isHidden = !has(.showing, info) || Self.skipped.contains(role)
        var value = text
        let isSecret = info.is_password || Self.isMasked(text)
        if isSecret { value = "" } else if text.isEmpty, info.has_value { value = info.value.formatted() }
        var states: [String] = []
        if isSecret { states.append("content hidden") }
        if has(.checked, info) { states.append("checked") } else if has(.checkable, info) { states.append("not checked") }
        if has(.pressed, info) { states.append("pressed") }
        if has(.selected, info) { states.append("selected") }
        if has(.expanded, info) { states.append("expanded") } else if has(.expandable, info) { states.append("collapsed") }
        if has(.focused, info) { states.append("focused") }
        // Toolkits use one or the other.
        if !has(.sensitive, info), !has(.enabled, info) { states.append("disabled") }
        let isEditable = has(.editable, info)
        if isEditable { states.append("editable") }
        return AccessibleNode(
            role: role, name: name, value: value, states: states,
            isContainer: Self.containers.contains(role) && !isEditable,
            isPlainText: Self.plainText.contains(role) && !isEditable, isHidden: isHidden,
            children: isHidden ? [] : children(handle))
    }

    func act(_ action: ElementAction, on handle: Accessible, in window: Accessible) throws {
        var reference = handle.reference
        switch action {
        case .press where handle == window:
            guard let title = describe(window, content: false)?.name, let socket = try? WaylandSession.socket(),
                  sky_toplevel_activate(socket, title)
            else { throw LinuxError("That window can't be brought to the front.") }
        case .press where describe(handle, content: false).map({ has(.editable, $0.info) }) == true:
            // Its action may be what Return does, which sends the form.
            guard sky_accessible_focus(connection, &reference) else {
                throw LinuxError("That field can't be given the keyboard this way. Use set_text, or click on it in a screenshot.")
            }
        case .press:
            guard sky_accessible_press(connection, &reference) else {
                throw LinuxError("That can't be pressed this way. Click on it in a screenshot instead.")
            }
        case .setText(let text):
            guard let before = describe(handle, content: true), has(.editable, before.info) else {
                throw LinuxError("That isn't a text field that can be changed.")
            }
            if before.info.has_editable_text, sky_accessible_set_text(connection, &reference, text) {
                // Some apps say yes and do nothing. Hidden text comes back as something else.
                guard !before.info.is_password, let now = describe(handle, content: true)?.text else { return }
                if now == text || now != before.text || Self.isMasked(now) { return }
            }
            try type(text, into: handle, in: window)
            guard !before.info.is_password else { return Thread.sleep(forTimeInterval: 0.2) }
            // The next action may count on it.
            let deadline = MonotonicClock.now + 2
            while true {
                let now = describe(handle, content: true)?.text ?? ""
                if now == text || Self.isMasked(now) { return }
                guard MonotonicClock.now < deadline else {
                    throw LinuxError("The text was typed, but the field shows something else. Read the screen again.")
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }

    /// It or a part of it: GTK's fields have the actual text field inside.
    private func hasFocus(_ handle: Accessible, depth: Int = 0) -> Bool {
        guard let found = describe(handle, content: false) else { return false }
        return has(.focused, found.info) || depth < 3 && children(handle, limit: 20).contains { hasFocus($0, depth: depth + 1) }
    }

    /// As a person would, for apps that can't be told. The keys go wherever the keyboard is, so be sure first.
    private func type(_ text: String, into handle: Accessible, in window: Accessible) throws {
        var reference = handle.reference
        _ = sky_accessible_focus(connection, &reference)
        let deadline = MonotonicClock.now + 1
        while true {
            toplevels = readToplevels()
            if hasFocus(handle), let frame = describe(window, content: false), isActive(frame.name, frame.info) { break }
            guard MonotonicClock.now < deadline else {
                throw LinuxError("That field didn't take the keyboard. Its window may not be in front.")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let control = KeyMap.usage(for: .control)
        for (usage, down) in [(control, true), (0x04, true), (0x04, false), (control, false)] {
            input(.key(usage: usage, down: down))
        }
        if text.isEmpty {
            for down in [true, false] { input(.key(usage: KeyMap.delete, down: down)) }
        } else {
            input(.text(text))
        }
    }
}

/// The session's setting that makes apps describe themselves.
public enum AccessibilitySwitch {
    private static let queue = DispatchQueue(label: "skybert.accessibility.switch")

    /// Turns it on when agents may read, and off again afterwards, unless it was on without us.
    public static func set(_ wanted: Bool, directory: URL, log: @escaping @Sendable (String) -> Void) {
        let marker = directory.appendingPathComponent("turned-on-accessibility")
        queue.async {
            var isOn = false
            guard sky_accessibility_enabled(&isOn) else {
                if wanted { log("agents can't read windows: at-spi2-core doesn't answer") }
                return
            }
            let isOurs = FileManager.default.fileExists(atPath: marker.path)
            if wanted, !isOn {
                if sky_accessibility_enable(true) { _ = FileManager.default.createFile(atPath: marker.path, contents: nil) }
            } else if !wanted, isOurs {
                if isOn { _ = sky_accessibility_enable(false) }
                try? FileManager.default.removeItem(at: marker)
            }
        }
    }
}
