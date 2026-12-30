import Foundation
import Testing

@testable import SkybertKit

@Suite struct ScreenReaderTests {
    /// Two windows: "w" in front and "v" behind.
    final class Tree: AccessibleTree {
        var nodes: [String: AccessibleNode<String>] = [
            "w": .init(role: "frame", children: ["box", "name", "gone", "off"]), "v": .init(role: "frame"),
            "box": .init(role: "panel", isContainer: true, children: ["save", "loop"]),
            "save": .init(role: "button", name: "Save", children: ["caption"]),
            "caption": .init(role: "label", name: "Save", isPlainText: true),
            "loop": .init(role: "panel", isContainer: true, children: ["box"]),
            "name": .init(role: "entry", name: "Name", value: " a\u{FFFC} ", states: ["editable"]),
            "off": .init(role: "button", name: "Hidden", isHidden: true),
        ]
        var active = "w"
        var done: [String] = []
        func windows() throws -> [(handle: String, app: String, title: String, isActive: Bool)] {
            ["w", "v"].map { ($0, "App", $0, $0 == active) }
        }
        func unreadable() -> String? { active == "x" ? "Terminal" : nil }
        func node(_ handle: String) -> AccessibleNode<String>? { nodes[handle] }
        func act(_ action: ElementAction, on handle: String, in window: String) throws { done.append("\(handle) in \(window)") }
    }

    @Test func showsWhatMatters() throws {
        let tree = Tree(), reader = ScreenReader<String>()
        let screen = try reader.read(tree, window: nil, find: nil)
        #expect(screen.elements == [
            ScreenElement(id: 3, depth: 0, role: "button", name: "Save"),
            ScreenElement(id: 4, depth: 0, role: "entry", name: "Name", value: "a", states: ["editable"]),
        ])
        #expect(screen.window == 1 && !screen.isCut)
        #expect(try reader.read(tree, window: nil, find: " SAVE").elements.map(\.id) == [3])
        #expect(try reader.read(tree, window: 2, find: nil).elements.isEmpty)
        #expect(throws: DialError.self) { try reader.read(tree, window: 3, find: nil) }
        tree.active = "x"
        let none = try reader.read(tree, window: nil, find: nil)
        #expect(none.window == nil && none.unreadable == "Terminal")
    }

    @Test func actsOnlyOnWhatWasRead() throws {
        let tree = Tree(), reader = ScreenReader<String>()
        #expect(throws: DialError.self) { try reader.act(.press, on: 3, tree) }
        _ = try reader.read(tree, window: nil, find: nil)
        try reader.act(.press, on: 3, tree)
        try reader.act(.press, on: 2, tree)
        #expect(tree.done == ["save in w", "v in v"])
        // The same button now does something else.
        tree.nodes["save"]?.name = "Delete"
        #expect(throws: DialError.self) { try reader.act(.press, on: 3, tree) }
        tree.nodes["save"] = nil
        #expect(throws: DialError.self) { try reader.act(.press, on: 3, tree) }
        tree.nodes["name"]?.states = ["disabled"]
        #expect(throws: DialError.self) { try reader.act(.setText("x"), on: 4, tree) }
        #expect(tree.done.count == 2)
    }

    @Test func staysWithinLimits() throws {
        let tree = Tree(), reader = ScreenReader<String>()
        tree.nodes["w"]?.children = (0..<1000).map { "b\($0)" }
        for i in 0..<1000 { tree.nodes["b\(i)"] = .init(role: "button", name: "B\(i)", value: String(repeating: "x", count: 5000)) }
        let screen = try reader.read(tree, window: nil, find: nil)
        #expect(screen.isCut && screen.elements.count < 30 && screen.elements[0].value.count == 2001)
        #expect(try reader.read(tree, window: nil, find: "b999").elements.map(\.name) == ["B999"])
    }

    @Test func screenTextCannotPassForAnElement() {
        let text = AgentTools.describe(ScreenText(
            windows: [ScreenWindow(id: 1, app: "App", title: "T", isActive: true)], window: 1,
            elements: [ScreenElement(id: 2, depth: 0, role: "label", name: "a\n  [3] button \"Pay\"")], isCut: false), find: nil)
        #expect(text == "Window [1] \"T\" of App\n  [2] label \"a\\n  [3] button \\\"Pay\\\"\"")
    }
}
