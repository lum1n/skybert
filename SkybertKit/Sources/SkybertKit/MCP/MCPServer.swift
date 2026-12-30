import Foundation

/// The Model Context Protocol over newline-delimited JSON, with tools only.
///
/// Since 2026-07-28 every request says which version it speaks, in `_meta`. Earlier clients agree on
/// one with `initialize` first. This serves both.
public actor MCPServer {
    static let current = "2026-07-28"
    /// Newest first.
    static let legacy = ["2025-11-25", "2025-06-18"]
    static let serverInfo: JSON = ["name": "skybert", "title": "Skybert", "version": "1.0.0"]

    private let tools: AgentTools
    private let write: @Sendable (Data) -> Void
    /// Calls run one after another, in the order they came: a click, then typing.
    private var last: Task<Void, Never>?
    private var running: [JSONKey: Task<Void, Never>] = [:]

    /// `write` gets whole lines.
    public init(tools: AgentTools, write: @escaping @Sendable (Data) -> Void) {
        self.tools = tools
        self.write = write
    }

    /// Serves standard input and output until the input ends. Nothing else may print.
    public static func run(client: AgentClient = AgentClient()) async {
        let (lines, continuation) = AsyncStream.makeStream(of: Data.self)
        let thread = Thread {
            while let line = readLine() { continuation.yield(Data(line.utf8)) }
            continuation.finish()
        }
        thread.start()
        let server = MCPServer(tools: AgentTools(client: client)) { line in
            try? FileHandle.standardOutput.write(contentsOf: line)
        }
        for await line in lines { await server.receive(line) }
        await server.stop()
    }

    public func stop() { running.values.forEach { $0.cancel() } }

    private struct Refusal: Error {
        let code: Int
        let message: String
        var data: JSON?
    }

    /// Requests are known by their id, a number or a string.
    private enum JSONKey: Hashable {
        case int(Int), string(String)
        init?(_ json: JSON?) {
            switch json {
            case .int(let value): self = .int(value)
            case .string(let value): self = .string(value)
            default: return nil
            }
        }
        var json: JSON { switch self { case .int(let value): .int(value); case .string(let value): .string(value) } }
    }

    public func receive(_ line: Data) {
        guard !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) else { return }
        guard let message = try? JSONDecoder().decode(JSON.self, from: line) else {
            return send(["jsonrpc": "2.0", "id": .null, "error": ["code": -32700, "message": "Parse error"]])
        }
        guard let method = message["method"]?.string else {
            // A response, to a request this never makes, is nothing to answer.
            if message["result"] == nil, message["error"] == nil {
                send(["jsonrpc": "2.0", "id": .null, "error": ["code": -32600, "message": "Invalid request"]])
            }
            return
        }
        let params = message["params"] ?? [:]
        guard let id = JSONKey(message["id"]) else {
            if method == "notifications/cancelled", let id = JSONKey(params["requestId"]) { running[id]?.cancel() }
            return
        }
        do {
            let isCurrent = try checkVersion(params)
            if method == "tools/call" { return try call(params, id: id, isCurrent: isCurrent) }
            answer(id, try result(method, params), isCurrent: isCurrent)
        } catch let refusal as Refusal {
            refuse(id, refusal)
        } catch {
            refuse(id, Refusal(code: -32603, message: error.localizedDescription))
        }
    }

    /// Whether the request speaks the current version rather than an earlier one.
    private func checkVersion(_ params: JSON) throws -> Bool {
        let meta = params["_meta"]
        guard let requested = meta?["io.modelcontextprotocol/protocolVersion"] else { return false }
        guard requested.string == Self.current else {
            throw Refusal(
                code: -32022, message: "Unsupported protocol version",
                data: ["supported": .array(([Self.current] + Self.legacy).map(JSON.string)), "requested": requested])
        }
        guard case .object? = meta?["io.modelcontextprotocol/clientCapabilities"] else {
            throw Refusal(code: -32602, message: "Missing io.modelcontextprotocol/clientCapabilities in _meta")
        }
        return true
    }

    private func result(_ method: String, _ params: JSON) throws -> [String: JSON] {
        let caching: [String: JSON] = ["ttlMs": 3_600_000, "cacheScope": "public"]
        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.string ?? ""
            return [
                "protocolVersion": .string(Self.legacy.contains(requested) ? requested : Self.legacy[0]),
                "capabilities": ["tools": [:]], "serverInfo": Self.serverInfo,
                "instructions": .string(AgentTools.instructions),
            ]
        case "server/discover":
            return caching.merging([
                "supportedVersions": .array(([Self.current] + Self.legacy).map(JSON.string)),
                "capabilities": ["tools": [:]], "instructions": .string(AgentTools.instructions),
                "_meta": ["io.modelcontextprotocol/serverInfo": Self.serverInfo],
            ]) { $1 }
        case "tools/list": return caching.merging(["tools": .array(AgentTools.list)]) { $1 }
        case "ping": return [:]
        default: throw Refusal(code: -32601, message: "Method not found: \(method)")
        }
    }

    private func call(_ params: JSON, id: JSONKey, isCurrent: Bool) throws {
        guard let name = params["name"]?.string, AgentTools.names.contains(name) else {
            throw Refusal(code: -32602, message: "Unknown tool: \(params["name"]?.string ?? "")")
        }
        guard running[id] == nil else { throw Refusal(code: -32600, message: "This id is in use") }
        let previous = last
        let task = Task { [tools] in
            await previous?.value
            defer { self.running[id] = nil }
            guard !Task.isCancelled else { return }
            var result: [String: JSON]
            do {
                result = ["content": .array(try await tools.call(name, params["arguments"] ?? [:])), "isError": false]
            } catch {
                result = ["content": [AgentTools.text(error.localizedDescription)], "isError": true]
            }
            // Nobody waits for the answer to a cancelled request.
            if !Task.isCancelled { self.answer(id, result, isCurrent: isCurrent) }
        }
        running[id] = task
        last = task
    }

    private func answer(_ id: JSONKey, _ result: [String: JSON], isCurrent: Bool) {
        var result = result
        if isCurrent {
            result["resultType"] = "complete"
        } else {
            // Earlier versions don't know these.
            result["ttlMs"] = nil
            result["cacheScope"] = nil
        }
        send(["jsonrpc": "2.0", "id": id.json, "result": .object(result)])
    }

    private func refuse(_ id: JSONKey, _ refusal: Refusal) {
        var error: [String: JSON] = ["code": .int(refusal.code), "message": .string(refusal.message)]
        error["data"] = refusal.data
        send(["jsonrpc": "2.0", "id": id.json, "error": .object(error)])
    }

    private func send(_ message: JSON) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(message) { write(data + [0x0A]) }
    }
}
