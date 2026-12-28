import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ServerSetupError: LocalizedError, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct CommandResult: Sendable, Equatable {
    public var output: String
    public var errors: String
    public var code: Int

    public init(output: String, errors: String = "", code: Int = 0) {
        self.output = output
        self.errors = errors
        self.code = code
    }
}

/// Runs one line of exe.dev's command language, which is the same over HTTPS and over ssh.
public protocol ExeRunner: Sendable {
    func run(_ command: String) async throws -> CommandResult
}

/// Creates the network's server on the user's exe.dev account, or finds the one an earlier run made.
/// Every step can be repeated, so setting up again after a failure carries on where it stopped.
public struct ExeDev: Sendable {
    public enum Step: Sendable, Equatable {
        case looking, creating, installing, publishing, checking
    }

    private static let prefix = "skybert-"
    /// Limits the key below to servers Skybert made: exe.dev adds the key's tag to those it creates.
    private static let tag = "skybert"

    private let runner: any ExeRunner
    private let isReachable: @Sendable (URL) async -> Bool
    private let pause: @Sendable () async throws -> Void

    public init(
        runner: any ExeRunner,
        isReachable: @escaping @Sendable (URL) async -> Bool = ExeDev.answersPing,
        pause: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(2)) }
    ) {
        self.runner = runner
        self.isReachable = isReachable
        self.pause = pause
    }

    /// Where the user approves a key. It lasts a day and reaches only servers tagged by Skybert.
    public static let approvalPage: URL = {
        var page = URLComponents(string: "https://exe.dev/suggest")!
        page.queryItems = [URLQueryItem(
            name: "command",
            value: "ssh-key generate-api-key --label=skybert --tag=\(tag) "
                + "'--cmds=new,ls,ssh,share port,share set-public' --exp=1d")]
        return page.url!
    }()

    /// The key in what the user pasted, which may have text around it.
    public static func key(in text: String) -> String? {
        text.split { !($0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0))) }
            .map(String.init)
            .first { ($0.hasPrefix("exe0.") || $0.hasPrefix("exe1.")) && $0.count > 8 && $0.utf8.count <= 8192 }
    }

    /// Returns the network's invite.
    public func setUp(progress: @Sendable (Step) async -> Void) async throws -> String {
        await progress(.looking)
        let name: String
        if let existing = try await existingServer() {
            name = existing
        } else {
            name = Self.prefix + Self.randomSuffix()
            await progress(.creating)
            // The smallest exe.dev makes. wired uses some 30 MB, and the plan's memory is shared by all servers.
            try await check("new --json --no-email --name=\(name) --tag=\(Self.tag) --cpu=1 --memory=2GB")
        }

        await progress(.installing)
        let url = "https://\(name).exe.xyz"
        let invite = try await install(on: name, script: ServerScript.text(name: name, relayURL: url))

        await progress(.publishing)
        try await check("share port \(name) \(ServerScript.relayPort) --json")
        try await check("share set-public \(name) --json")

        await progress(.checking)
        for _ in 0..<30 {
            if await isReachable(URL(string: "\(url)/ping")!) { return invite }
            try await pause()
        }
        throw ServerSetupError("The server \(name) is set up, but \(url) doesn't answer. Try again in a minute.")
    }

    private func existingServer() async throws -> String? {
        struct List: Decodable {
            struct VM: Decodable { var vm_name: String }
            var vms: [VM]?
        }
        let output = try await check("ls --json")
        guard let list = try? JSONDecoder().decode(List.self, from: Data(output.utf8)) else {
            throw ServerSetupError("exe.dev sent a list of servers Skybert can't read.")
        }
        // Sorted, so every Mac picks the same one.
        return (list.vms ?? []).map(\.vm_name).filter(Self.isServerName).sorted().first
    }

    private func install(on name: String, script: String) async throws -> String {
        // Base64 has nothing for the two shells on the way to interpret.
        let command = "ssh \(name) 'echo \(Data(script.utf8).base64EncodedString()) | base64 -d | sudo sh'"
        var last = CommandResult(output: "", code: 1)
        for attempt in 0..<30 {
            if attempt > 0 { try await pause() }
            last = try await runner.run(command)
            if last.code == 0, let invite = ServerScript.invite(in: last.output) { return invite }
            // Before the script runs, the server may just not have started yet.
            if last.output.contains(ServerScript.started) { break }
        }
        throw ServerSetupError("Couldn't set up the server \(name): \(Self.reason(last))")
    }

    @discardableResult
    private func check(_ command: String) async throws -> String {
        let result = try await runner.run(command)
        guard result.code == 0 else { throw ServerSetupError("exe.dev: \(Self.reason(result))") }
        return result.output
    }

    static func isServerName(_ name: String) -> Bool {
        name.hasPrefix(prefix) && name.count == prefix.count + 8 && NodeName.isValid(name)
    }

    private static func randomSuffix() -> String {
        String((0..<8).map { _ in "abcdefghijkmnpqrstuvwxyz23456789".randomElement()! })
    }

    /// The last thing a failed command said. Never the invite.
    static func reason(_ result: CommandResult) -> String {
        struct Failure: Decodable { var error: String }
        for text in [result.errors, result.output] {
            if let failure = try? JSONDecoder().decode(Failure.self, from: Data(text.utf8)) { return failure.error }
        }
        let lines = (result.output + "\n" + result.errors).split(whereSeparator: \.isNewline)
            .filter { !$0.contains("wired1") && !$0.contains(ServerScript.started) && !$0.allSatisfy(\.isWhitespace) }
        return lines.last.map { String($0.prefix(300)) } ?? "it failed without saying why (code \(result.code))"
    }

    /// Whether the relay itself answers. A private server answers too, by sending us to a login page.
    public static func answersPing(_ url: URL) async -> Bool {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200 && response.url?.host == url.host
            && response.url?.path == url.path
    }
}

/// exe.dev over HTTPS, with the key the user approved. The key is only ever held in memory.
public struct ExeHTTPSRunner: ExeRunner {
    private let key: String

    public init(key: String) { self.key = key }

    public func run(_ command: String) async throws -> CommandResult {
        // Blank lines every 30 s keep the request alive, and `new` may take 9 minutes.
        var request = URLRequest(url: URL(string: "https://exe.dev/exec")!, timeoutInterval: 600)
        request.httpMethod = "POST"
        request.httpBody = Data(command.utf8)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/x-ndjson", forHTTPHeaderField: "Accept")
        let (body, response) = try await URLSession.shared.data(for: request)
        return try Self.result(
            status: (response as? HTTPURLResponse)?.statusCode ?? 0, isStream: response.mimeType == "application/x-ndjson",
            body: body)
    }

    /// Only `ssh` streams its output line by line; other commands answer with plain JSON.
    static func result(status: Int, isStream: Bool, body: Data) throws -> CommandResult {
        let text = String(decoding: body, as: UTF8.self)
        switch status {
        case 200: break
        case 401: throw ServerSetupError("exe.dev didn't accept the key. Approve a new one and paste it again.")
        default: return CommandResult(output: "", errors: text, code: status == 0 ? 1 : status)
        }
        guard isStream else { return CommandResult(output: text) }
        struct Line: Decodable {
            var stdout: Data?
            var stderr: Data?
            var exit_code: Int?
            var error: String?
        }
        var output = Data(), errors = Data()
        var code: Int?
        for line in text.split(whereSeparator: \.isNewline) {
            guard let line = try? JSONDecoder().decode(Line.self, from: Data(line.utf8)) else { continue }
            if let data = line.stdout { output += data }
            if let data = line.stderr { errors += data }
            if let error = line.error { errors += Data("\n\(error)".utf8) }
            if let value = line.exit_code { code = value }
        }
        // Without an exit code, the reply was cut off.
        return CommandResult(
            output: String(decoding: output, as: UTF8.self), errors: String(decoding: errors, as: UTF8.self),
            code: code ?? 1)
    }
}
