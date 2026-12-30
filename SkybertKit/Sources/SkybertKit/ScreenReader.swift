import Foundation

// The screen as text, from what apps tell screen readers. The platforms bring the tree
// (`AccessibleTree`); what to show of it, and what a number stands for, is decided here.

public struct ScreenWindow: Codable, Sendable, Equatable {
    public var id: Int
    public var app: String
    public var title: String
    /// Has the keyboard.
    public var isActive: Bool

    public init(id: Int, app: String, title: String, isActive: Bool) {
        self.id = id
        self.app = app
        self.title = title
        self.isActive = isActive
    }
}

public struct ScreenElement: Codable, Sendable, Equatable {
    /// To act on it.
    public var id: Int
    /// How many of the elements shown contain it.
    public var depth: Int
    public var role: String
    public var name: String
    /// What is entered, chosen or written there. Never a password.
    public var value: String
    /// Such as "checked" or "disabled".
    public var states: [String]

    public init(id: Int, depth: Int, role: String, name: String = "", value: String = "", states: [String] = []) {
        self.id = id
        self.depth = depth
        self.role = role
        self.name = name
        self.value = value
        self.states = states
    }
}

public struct ScreenText: Codable, Sendable, Equatable {
    public var windows: [ScreenWindow]
    /// The one `elements` are in; nil if none was named and none is active.
    public var window: Int?
    public var elements: [ScreenElement]
    /// There was more than fits.
    public var isCut: Bool
    /// The window with the keyboard, if it can't be read.
    public var unreadable: String?

    public init(
        windows: [ScreenWindow], window: Int?, elements: [ScreenElement], isCut: Bool, unreadable: String? = nil
    ) {
        self.unreadable = unreadable
        self.windows = windows
        self.window = window
        self.elements = elements
        self.isCut = isCut
    }
}

public enum ElementAction: Codable, Sendable, Equatable {
    /// What a click on it would do. Brings a window to the front.
    case press
    /// Replaces what is entered.
    case setText(String)
}

/// One node as the platform describes it.
public struct AccessibleNode<Handle: Hashable> {
    public var role: String
    public var name: String
    public var value: String
    public var states: [String]
    /// Only there to arrange others.
    public var isContainer: Bool
    /// Text that often just repeats what it is in.
    public var isPlainText: Bool
    /// Neither it nor anything in it can be seen.
    public var isHidden: Bool
    public var children: [Handle]

    public init(
        role: String, name: String = "", value: String = "", states: [String] = [], isContainer: Bool = false,
        isPlainText: Bool = false, isHidden: Bool = false, children: [Handle] = []
    ) {
        self.role = role
        self.name = name
        self.value = value
        self.states = states
        self.isContainer = isContainer
        self.isPlainText = isPlainText
        self.isHidden = isHidden
        self.children = children
    }
}

public protocol AccessibleTree {
    associatedtype Handle: Hashable
    func windows() throws -> [(handle: Handle, app: String, title: String, isActive: Bool)]
    /// The window with the keyboard, if it isn't one of `windows`.
    func unreadable() -> String?
    /// Nil if it is gone.
    func node(_ handle: Handle) -> AccessibleNode<Handle>?
    /// `window` is the one the element was read in.
    func act(_ action: ElementAction, on handle: Handle, in window: Handle) throws
}

/// Numbers what it reads, so that an agent can name it. Use from one thread at a time.
public final class ScreenReader<Handle: Hashable> {
    private struct Known {
        var handle: Handle
        var window: Handle
        /// To notice that the app now uses it for something else.
        var role: String
        var name: String
    }

    private var known: [Int: Known] = [:]
    private var numbers: [Handle: Int] = [:]
    private var last = 0

    // Large enough for most windows, small enough for a model.
    static var maxElements: Int { 400 }
    static var maxCharacters: Int { 40_000 }
    static var maxValue: Int { 2_000 }
    static var maxNodes: Int { 20_000 }
    static var maxKnown: Int { 50_000 }
    static var maxDepth: Int { 200 }

    public init() {}

    /// `window` is a number from an earlier reading. With `find`, only what mentions it.
    public func read<Tree: AccessibleTree>(
        _ tree: Tree, window: Int?, find: String?, seconds: Double = 5
    ) throws -> ScreenText where Tree.Handle == Handle {
        if known.count > Self.maxKnown { (known, numbers) = ([:], [:]) }
        let deadline = MonotonicClock.now + seconds
        let found = try tree.windows()
        let windows = found.map { window in
            ScreenWindow(
                id: number(window.handle, in: window.handle, role: "window", name: ""), app: window.app,
                title: window.title, isActive: window.isActive)
        }
        guard let chosen = window.map({ id in windows.firstIndex { $0.id == id } }) ?? windows.firstIndex(where: \.isActive)
        else {
            if window != nil { throw DialError("That window is gone. Read the screen again.") }
            return ScreenText(windows: windows, window: nil, elements: [], isCut: false, unreadable: tree.unreadable())
        }

        let root = found[chosen].handle
        let find = find?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        var elements: [ScreenElement] = []
        var isCut = false
        var characters = 0
        var visited: Set<Handle> = [root]
        // In reading order, with what surrounds each node.
        var stack: [(handle: Handle, depth: Int, around: String, level: Int)] =
            (tree.node(root)?.children ?? []).reversed().map { ($0, 0, "", 0) }
        while let next = stack.popLast() {
            guard elements.count < Self.maxElements, characters < Self.maxCharacters, visited.count < Self.maxNodes,
                  next.level < Self.maxDepth, MonotonicClock.now < deadline
            else {
                isCut = true
                break
            }
            // A tree with a loop in it would never end.
            guard visited.insert(next.handle).inserted, let node = tree.node(next.handle), !node.isHidden else { continue }
            let name = Self.tidy(node.name)
            var value = Self.tidy(node.value)
            if value == name { value = "" }
            let repeats = node.isPlainText && next.around.contains(value.isEmpty ? name : value)
            let isEmpty = name.isEmpty && value.isEmpty
            let shows = !repeats && !(node.isContainer && isEmpty) && !(node.isPlainText && isEmpty)
                && (find.isEmpty || "\(node.role) \(name) \(value)".lowercased().contains(find))
            if shows {
                elements.append(ScreenElement(
                    id: number(next.handle, in: root, role: node.role, name: node.name), depth: next.depth,
                    role: node.role, name: name, value: value, states: node.states))
                characters += name.count + value.count + 20
            }
            let around = isEmpty ? next.around : "\(name)\n\(value)"
            for child in node.children.reversed() {
                stack.append((child, next.depth + (shows ? 1 : 0), around, next.level + 1))
            }
        }
        return ScreenText(windows: windows, window: windows[chosen].id, elements: elements, isCut: isCut,
            unreadable: windows[chosen].isActive ? nil : tree.unreadable())
    }

    public func act<Tree: AccessibleTree>(_ action: ElementAction, on id: Int, _ tree: Tree) throws
    where Tree.Handle == Handle {
        guard let element = known[id] else { throw DialError("There is no element \(id). Read the screen first.") }
        guard let node = tree.node(element.handle), !node.isHidden, element.role == "window" || node.role == element.role,
              element.role == "window" || node.name == element.name
        else { throw DialError("Element \(id) has changed or is gone. Read the screen again.") }
        guard !node.states.contains("disabled") else { throw DialError("Element \(id) is disabled.") }
        try tree.act(action, on: element.handle, in: element.window)
    }

    /// The same thing keeps its number.
    private func number(_ handle: Handle, in window: Handle, role: String, name: String) -> Int {
        let id = numbers[handle] ?? last + 1
        last = max(last, id)
        numbers[handle] = id
        known[id] = Known(handle: handle, window: window, role: role, name: name)
        return id
    }

    /// Without the characters that stand for embedded objects, and not endless.
    private static func tidy(_ text: String) -> String {
        let text = text.replacingOccurrences(of: "\u{FFFC}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > maxValue ? text.prefix(maxValue) + "…" : text
    }
}
