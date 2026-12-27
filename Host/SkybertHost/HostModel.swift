import AppKit
import Observation
import SkybertKit

/// Talks to skybertd, which does the work whether or not this app runs.
@MainActor @Observable
final class HostModel {
    private(set) var status: HostStatus?
    private(set) var isInstalled = Installer.isInstalled
    private(set) var needsUpdate = false
    private(set) var problem: String?
    private(set) var busy = false
    private let client = AdminClient()

    init() {
        Task {
            while true {
                await refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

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
    func leave() { run { try await self.send(.leave) } }
    func requestPermissions() { run { try await self.send(.requestPermissions) } }

    func setAllowed(_ name: String, _ allowed: Bool) {
        var names = Set(status?.allowed ?? [])
        if allowed { names.insert(name) } else { names.remove(name) }
        run { try await self.send(.setAllowed(names.sorted())) }
    }

    func invite() async -> String? {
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
            await refresh()
        }
    }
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
