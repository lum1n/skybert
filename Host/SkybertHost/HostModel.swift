import AppKit
import Observation
import SkybertKit
import SkybertViewer

/// Talks to skybertd, which does the work whether or not this app runs.
@MainActor @Observable
final class HostModel {
    private(set) var status: HostStatus?
    private(set) var isInstalled = Installer.isInstalled
    private(set) var needsUpdate = false
    private(set) var problem: String?
    private(set) var busy = false
    /// What the setup is doing, while it runs.
    private(set) var progress: String?
    /// The browser is open, and the user has a key to bring back from it.
    private(set) var needsKey = false
    /// The invite being shown as a code.
    var shownInvite: String?
    private let client = AdminClient()

    init() {
        Task {
            while true {
                await refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Everything else in the network. It doesn't say which of them share their screen.
    var computers: [NetworkMember] { status?.members.filter { !$0.isAnchor } ?? [] }

    var summary: String {
        guard isInstalled else { return "Not installed" }
        guard let status else { return "The service isn't running" }
        return switch status.network {
        case .notConfigured: "Not in a network"
        case .joining: "Joining…"
        case .joined: "Ready as \(status.name ?? "")"
        case .failed(let why): "Can't join: \(why)"
        }
    }

    func refresh() async {
        isInstalled = Installer.isInstalled
        needsUpdate = isInstalled && Installer.needsUpdate
        guard isInstalled, case .status(let new)? = try? await client.request(.status) else {
            status = nil
            return
        }
        status = new
    }

    func join(name: String, invite: String) { run { try await self.send(.join(name: name, invite: invite)) } }

    /// Everything between a fresh Mac and a code to scan: the service, a server, and joining its network.
    func setUp(name: String) {
        needsKey = false
        run {
            if self.status == nil {
                self.progress = "Installing the service…"
                if !self.isInstalled || self.needsUpdate { try await Installer.run("install.sh") }
                await self.refresh()
                // The user cancelled.
                guard self.isInstalled else { return }
                try await self.wait(seconds: 20, "The service didn't start.") { self.status != nil }
            }
            self.progress = "Looking for your exe.dev account…"
            if let runner = await ExeSSHRunner.ifSignedIn() {
                try await self.setUp(name: name, runner: runner)
            } else {
                self.openApprovalPage()
            }
        }
    }

    func setUp(name: String, pasted: String) {
        guard let key = ExeDev.key(in: pasted) else {
            problem = "That isn't an exe.dev key. It starts with “exe1.”."
            return
        }
        needsKey = false
        run {
            do {
                try await self.setUp(name: name, runner: ExeHTTPSRunner(key: key))
            } catch {
                // The key is still good for most failures, and may still be on the clipboard.
                self.needsKey = true
                throw error
            }
        }
    }

    func openApprovalPage() {
        needsKey = true
        NSWorkspace.shared.open(ExeDev.approvalPage)
    }

    func cancelSetUp() {
        needsKey = false
        problem = nil
    }

    func showInvite() { Task { shownInvite = await invite() } }

    private func setUp(name: String, runner: any ExeRunner) async throws {
        let invite = try await ExeDev(runner: runner).setUp { step in
            await MainActor.run {
                self.progress = switch step {
                case .looking: "Looking for your server…"
                case .creating: "Creating your server. This can take a few minutes…"
                case .installing: "Setting up your server…"
                case .publishing, .checking: "Checking that your server can be reached…"
                }
            }
        }
        progress = "Joining your network…"
        try await send(.join(name: name, invite: invite))
        guard problem == nil else { return }
        try await wait(seconds: 60, "The server is ready, but this Mac hasn't joined yet. It keeps trying.") {
            if case .failed(let why)? = self.status?.network { throw ServerSetupError("Can't join: \(why)") }
            return self.status?.network == .joined
        }
        shownInvite = await self.invite()
    }

    private func wait(seconds: Int, _ message: String, until done: () throws -> Bool) async throws {
        for _ in 0..<seconds {
            if try done() { return }
            try await Task.sleep(for: .seconds(1))
            await refresh()
        }
        guard try done() else { throw ServerSetupError(message) }
    }

    func leave() { run { try await self.send(.leave) } }
    func requestPermissions() { run { try await self.send(.requestPermissions) } }

    func setAllowed(_ name: String, _ allowed: Bool) {
        var names = Set(status?.allowed ?? [])
        if allowed { names.insert(name) } else { names.remove(name) }
        run { try await self.send(.setAllowed(names.sorted())) }
    }

    private func invite() async -> String? {
        do {
            switch try await client.request(.invite) {
            case .invite(let invite): return invite
            case .failed(let why): problem = why
            case .status: break
            }
        } catch {
            problem = error.localizedDescription
        }
        return nil
    }

    func install() { run { try await Installer.run("install.sh") } }
    func uninstall() { run { try await Installer.run("uninstall.sh") } }

    private func send(_ request: AdminRequest) async throws {
        switch try await client.request(request) {
        case .status(let new): status = new
        case .failed(let why): problem = why
        case .invite: break
        }
    }

    private func run(_ body: @escaping () async throws -> Void) {
        busy = true
        problem = nil
        Task {
            do { try await body() } catch { problem = error.localizedDescription }
            busy = false
            progress = nil
            await refresh()
        }
    }
}

/// Other computers are reached through the service, as this Mac.
extension HostModel: Connector {
    var deviceName: String { status?.name ?? "this Mac" }
    func dial(_ service: Service, on computer: String) async throws -> any ByteStream {
        try await DaemonDialer().dial(service, on: computer)
    }
    /// The service looks after the network, also for those viewing this Mac.
    func rejoin() async {}
    func isDirect(to computer: String) -> Bool? { computers.first { $0.name == computer }?.isDirect }
}

/// Runs the bundled scripts as root, after the system asks for an administrator.
enum Installer {
    private static let tools = ["skybertd", "skybert-agent"]

    private static func installed(_ tool: String) -> String { "\(LocalPaths.support)/bin/\(tool)" }

    static var isInstalled: Bool { tools.allSatisfy { FileManager.default.fileExists(atPath: installed($0)) } }

    /// Whether this app brings another build than the installed one.
    static var needsUpdate: Bool {
        tools.contains { tool in
            guard let bundled = Bundle.main.url(forAuxiliaryExecutable: tool) else { return false }
            return !FileManager.default.contentsEqual(atPath: bundled.path, andPath: installed(tool))
        }
    }

    static func run(_ script: String) async throws {
        guard let path = Bundle.main.resourceURL?.appendingPathComponent(script).path else { return }
        // osascript gets the path as an argument, so nothing in it can become script.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "on run argv",
            "-e", "do shell script \"/bin/bash \" & quoted form of item 1 of argv with administrator privileges",
            "-e", "end run", path,
        ]
        let errors = Pipe()
        process.standardError = errors
        let code = try await withCheckedThrowingContinuation { (done: CheckedContinuation<Int32, Error>) in
            process.terminationHandler = { done.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { done.resume(throwing: error) }
        }
        guard code != 0 else { return }
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        // -128: the user cancelled.
        if message.contains("-128") { return }
        throw NSError(domain: "Skybert", code: Int(code), userInfo: [NSLocalizedDescriptionKey: message])
    }
}
