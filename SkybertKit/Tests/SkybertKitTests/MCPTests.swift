import Foundation
import Testing

@testable import SkybertKit

/// An agent's side of the protocol, against a fake computer.
@Suite struct MCPTests {
    final class Harness: Sendable {
        let mac: FakeMac
        let server: MCPServer
        let lines = Locked<[JSON]>([])

        init(kind: SessionState = .user(name: "vegard")) {
            let mac = FakeMac(name: "desk", kind: kind)
            self.mac = mac
            let host = HostServer(backend: mac)
            let client = AgentClient {
                HostStatus(
                    name: "laptop", network: .joined,
                    members: [NetworkMember(name: "desk", isAnchor: false, isDirect: false), NetworkMember(name: "vps", isAnchor: true)],
                    allowed: [], connected: [], session: nil, permissions: nil)
            } dial: { computer in
                guard computer == "desk" else { throw DialError("no route") }
                let (near, far) = MemoryStream.pair()
                Task { await host.serve(far, service: .agent, peer: "laptop") }
                return near
            }
            server = MCPServer(tools: AgentTools(client: client, settle: 0)) { [lines] line in
                #expect(line.last == 0x0A && line.filter { $0 == 0x0A }.count == 1)
                let json = try? JSONDecoder().decode(JSON.self, from: line)
                lines.withLock { $0.append(json ?? .null) }
            }
        }

        func send(_ message: JSON) async throws { await server.receive(try JSONEncoder().encode(message)) }

        func ask(_ method: String, _ params: JSON = [:], id: JSON = 1) async throws -> JSON {
            let before = lines.withLock { $0.count }
            try await send(["jsonrpc": "2.0", "id": id, "method": .string(method), "params": params])
            try await eventually { [lines] in lines.withLock { $0.count } > before }
            let answer = lines.withLock { $0[before] }
            #expect(answer["id"] == id && answer["jsonrpc"] == "2.0")
            return answer
        }

        func call(_ tool: String, _ arguments: JSON) async throws -> JSON {
            try #require(try await ask("tools/call", ["name": .string(tool), "arguments": arguments])["result"])
        }

        var inputs: [InputEvent] { mac.inputs.withLock { $0 } }
    }

    static let meta: JSON = [
        "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": [:],
    ]

    @Test func greetsEarlierClients() async throws {
        let harness = Harness()
        let result = try await harness.ask("initialize", ["protocolVersion": "2025-06-18", "capabilities": [:]])["result"]
        #expect(result?["protocolVersion"] == "2025-06-18")
        #expect(result?["serverInfo"]?["name"] == "skybert")
        #expect(try await harness.ask("initialize", ["protocolVersion": "1900-01-01"])["result"]?["protocolVersion"] == "2025-11-25")
        try await harness.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        #expect(try await harness.ask("ping", id: "a")["result"] == [:])
        let list = try await harness.ask("tools/list")["result"]
        #expect(list?["tools"]?.array?.count == 11)
        #expect(list?["resultType"] == nil && list?["ttlMs"] == nil)
    }

    @Test func servesTheCurrentVersion() async throws {
        let harness = Harness()
        let found = try await harness.ask("server/discover", ["_meta": Self.meta])["result"]
        #expect(found?["resultType"] == "complete" && found?["supportedVersions"]?.array?.first == "2026-07-28")
        let list = try await harness.ask("tools/list", ["_meta": Self.meta])["result"]
        #expect(list?["resultType"] == "complete" && list?["ttlMs"] != nil && list?["cacheScope"] == "public")
        let result = try await harness.ask("tools/call", ["name": "list_computers", "_meta": Self.meta])["result"]
        #expect(result?["resultType"] == "complete" && result?["isError"] == false)

        var meta = ["io.modelcontextprotocol/protocolVersion": JSON.string("2099-01-01")]
        let error = try await harness.ask("tools/list", ["_meta": .object(meta)])["error"]
        #expect(error?["code"] == -32022 && error?["data"]?["requested"] == "2099-01-01")
        meta["io.modelcontextprotocol/protocolVersion"] = "2026-07-28"
        #expect(try await harness.ask("tools/list", ["_meta": .object(meta)])["error"]?["code"] == -32602)
    }

    @Test func refusesWhatItDoesNotKnow() async throws {
        let harness = Harness()
        #expect(try await harness.ask("resources/list")["error"]?["code"] == -32601)
        #expect(try await harness.ask("tools/call", ["name": "rm"])["error"]?["code"] == -32602)
        await harness.server.receive(Data("{oops".utf8))
        #expect(harness.lines.withLock { $0.last }?["error"]?["code"] == -32700)
        for (tool, arguments) in [
            ("click", ["computer": "desk", "x": 5]), ("click", ["computer": "desk", "x": 5000, "y": 5]),
            ("click", ["x": 5, "y": 5]), ("click", ["computer": "desk", "x": 5, "y": 5, "display": 9]),
            ("press_key", ["computer": "desk", "keys": "ctrl+nothing"]), ("type_text", ["computer": "desk"]),
            ("screenshot", ["computer": "nowhere"]), ("screenshot", ["computer": "control@desk"]),
        ] as [(String, JSON)] {
            #expect(try await harness.call(tool, arguments)["isError"] == true, "\(tool) \(arguments)")
        }
        #expect(harness.inputs.isEmpty)
    }

    @Test func seesAndPointsAtPixels() async throws {
        let harness = Harness()
        #expect(try await harness.call("list_computers", [:])["content"]?.array?.first?["text"] == "desk (relayed)")
        // 1440×900 points at 2x.
        let shot = try #require(try await harness.call("screenshot", ["computer": "desk"])["content"]?.array)
        #expect(shot[0]["text"]?.string?.contains("1568×980. Displays: 1 Built-in, 2 External") == true)
        #expect(shot[1]["type"] == "image" && shot[1]["data"]?.string == Data("desk".utf8).base64EncodedString())

        _ = try await harness.call("click", ["computer": "desk", "x": 784, "y": 490, "count": 2, "modifiers": ["shift"]])
        #expect(harness.inputs == [
            .pointer(x: 720, y: 450), .key(usage: 0xE1, down: true),
            .button(.left, down: true, clicks: 1), .button(.left, down: false, clicks: 1),
            .button(.left, down: true, clicks: 2), .button(.left, down: false, clicks: 2), .key(usage: 0xE1, down: false),
        ])

        // An eighth of the screen is 360 pixels of the panel, and coordinates stay what they were.
        let part = try await harness.call("screenshot", ["computer": "desk", "region": ["x": 0, "y": 0, "width": 196, "height": 98]])
        #expect(part["content"]?.array?[0]["text"]?.string?.contains("360×180, zoomed in") == true)
        harness.mac.inputs.withLock { $0 = [] }
        let moved = try await harness.call("move", ["computer": "desk", "x": 784, "y": 490, "screenshot": true])
        #expect(moved["content"]?.array?.compactMap { $0["type"]?.string } == ["text", "text", "image"])
        #expect(harness.inputs == [.pointer(x: 720, y: 450)])

        // Without having seen it, on a display that is shown a little smaller.
        harness.mac.inputs.withLock { $0 = [] }
        _ = try await harness.call("scroll", ["computer": "desk", "display": 2, "x": 784, "y": 441, "dy": 49])
        #expect(harness.inputs == [.pointer(x: 960, y: 540), .scroll(dx: 0, dy: -60)])
    }

    @Test func dragsInSeveralMoves() async throws {
        let harness = Harness()
        _ = try await harness.call("drag", ["computer": "desk", "from_x": 0, "from_y": 0, "to_x": 784, "to_y": 490])
        #expect(harness.inputs.first == .pointer(x: 0, y: 0))
        #expect(harness.inputs[1] == .button(.left, down: true, clicks: 1))
        #expect(harness.inputs.suffix(2) == [.pointer(x: 720, y: 450), .button(.left, down: false, clicks: 1)])
        #expect(harness.inputs.count == 23)
    }

    @Test func callsRunInOrderAndCanBeCancelled() async throws {
        let harness = Harness()
        for (id, text) in ["one", "two", "three"].enumerated() {
            try await harness.send([
                "jsonrpc": "2.0", "id": .int(id), "method": "tools/call",
                "params": ["name": "type_text", "arguments": ["computer": "desk", "text": .string(text)]],
            ])
        }
        try await harness.send(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 2]])
        try await eventually { harness.lines.withLock { $0.count } == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.lines.withLock { $0.map { $0["id"] } } == [0, 1])
        #expect(harness.inputs == [.text("one"), .text("two")])
    }

    @Test func staysOutOfTheLoginWindow() async throws {
        let harness = Harness(kind: .loginWindow)
        let result = try await harness.call("type_text", ["computer": "desk", "text": "hunter2"])
        #expect(result["isError"] == true)
        #expect(result["content"]?.array?.first?["text"] == "Nobody is logged in on that computer.")
        #expect(harness.inputs.isEmpty)
    }

    @Test func letsGoOfWhatAnAgentLeavesHeld() async throws {
        let mac = FakeMac(name: "desk", kind: .user(name: "vegard"))
        let host = HostServer(backend: mac)
        let client = AgentClient(timeout: 0.3, status: { throw TimedOut() }) { computer in
            let (near, far) = MemoryStream.pair()
            if computer == "desk" { Task { await host.serve(far, service: .agent, peer: "laptop") } }
            return near
        }
        #expect(try await client.request(.perform([.input(.key(usage: 4, down: true))], display: 1), on: "desk") == .done)
        #expect(mac.inputs.withLock { $0 } == [.key(usage: 4, down: true), .key(usage: 4, down: false)])
        await #expect(throws: DialError("silent didn't answer in time.")) { try await client.request(.displays, on: "silent") }
    }

    @Test func readsKeys() {
        #expect(KeyCombination("ctrl+shift+t")?.usages == [0xE0, 0xE1, 0x17])
        #expect(KeyCombination("Return")?.usages == [0x28])
        #expect(KeyCombination("Page_Down")?.usages == [0x4E])
        #expect(KeyCombination("cmd")?.usages == [0xE3])
        #expect(KeyCombination("F12")?.usages == [0x45])
        #expect(KeyCombination("ctrl++")?.usages == [0xE0, 0xE1, 0x2E])
        #expect(KeyCombination("+")?.usages == [0xE1, 0x2E])
        #expect(KeyCombination("ctrl+_")?.usages == [0xE0, 0xE1, 0x2D])
        #expect(KeyCombination("?")?.usages == [0xE1, 0x38])
        #expect(KeyCombination(" ")?.usages == [0x2C])
        for wrong in ["", "a+b", "hyper+x", "ctrl+", "ctrl+ctrl", "å"] { #expect(KeyCombination(wrong) == nil, "\(wrong)") }
    }

    @Test func laysOutScreenshots() throws {
        let display = DisplayInfo(id: 1, name: "", width: 1280, height: 720, scale: 1.5)
        func layout(_ region: ScreenRegion?, _ maxSide: Int = 1568) -> ScreenshotLayout? {
            ScreenshotLayout(display: display, pixelWidth: 1920, pixelHeight: 1080, region: region, maxSide: maxSide)
        }
        let full = try #require(layout(nil))
        #expect((full.width, full.height) == (1920, 1080) && (full.outputWidth, full.outputHeight) == (1568, 882))
        // Cut off at the edges, and never enlarged.
        let corner = try #require(layout(ScreenRegion(x: 1200, y: 700, width: 500, height: 500)))
        #expect((corner.x, corner.y, corner.width, corner.height) == (1800, 1050, 120, 30))
        #expect((corner.outputWidth, corner.outputHeight) == (120, 30))
        #expect(layout(ScreenRegion(x: 2000, y: 0, width: 10, height: 10)) == nil)
        #expect(layout(ScreenRegion(x: 0, y: 0, width: -5, height: 10)) == nil)
    }
}
