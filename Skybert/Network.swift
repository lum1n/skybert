import Foundation
import Observation
import Security
import SkybertKit
import SkybertViewer
import Wired
import WiredBridge

/// This device's place in the wired network.
@MainActor @Observable
final class Network: Connector {
    enum State: Equatable {
        case idle
        case joining
        case joined
        case failed(String)
    }

    struct Mac: Identifiable, Equatable {
        var name: String
        var isDirect: Bool?
        var id: String { name }
    }

    private(set) var state = State.idle
    private(set) var macs: [Mac] = []
    private(set) var isConfigured: Bool
    private(set) var deviceName: String
    private var node: WiredNode?
    private var joining: Task<WiredNode, Error>?

    init() {
        let name = UserDefaults.standard.string(forKey: "deviceName") ?? ""
        deviceName = name
        isConfigured = !name.isEmpty && Invite.load() != nil
    }

    func configure(name: String, invite: String) async throws {
        let invite = invite.trimmingCharacters(in: .whitespacesAndNewlines)
        await disconnect()
        try Invite.save(invite)
        deviceName = name
        do {
            _ = try await connectedNode()
        } catch {
            Invite.delete()
            state = .idle
            throw error
        }
        UserDefaults.standard.set(name, forKey: "deviceName")
        isConfigured = true
    }

    func forget() async {
        await disconnect()
        Invite.delete()
        UserDefaults.standard.removeObject(forKey: "deviceName")
        isConfigured = false
        macs = []
    }

    /// The app is in front again. iOS closes sockets of suspended apps, so check that the node still works.
    func resume() {
        guard isConfigured else { return }
        Task { _ = try? await connectedNode() }
    }

    func refresh() {
        guard let node else { return }
        // Anchors only run the network; a Mac could be one, but Skybert's Macs join as members.
        macs = node.members().filter { !$0.anchor && $0.name != deviceName }.map(\.name).sorted()
            .map { Mac(name: $0, isDirect: isDirect(to: $0)) }
    }

    func isDirect(to computer: String) -> Bool? { node?.path(node: computer).map { $0 == .direct } }

    /// Opens a stream to a Mac, joining first if needed. A failed dial can mean the node didn't
    /// survive the background, so `rejoin` starts a new one.
    func dial(_ service: Service, on mac: String) async throws -> any ByteStream {
        try await connectedNode().open(service, on: mac)
    }

    func rejoin() async {
        await disconnect()
        _ = try? await connectedNode()
    }

    private func connectedNode() async throws -> WiredNode {
        if let node { return node }
        if let joining { return try await joining.value }
        guard let invite = Invite.load() else { throw CocoaError(.userCancelled) }
        state = .joining
        let directory = URL.applicationSupportDirectory.appending(path: "wired")
        let options = JoinOptions(name: deviceName, invite: invite, stateDir: directory.path)
        let task = Task { () throws -> WiredNode in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // The node's key identifies this device: it must not move to another in a backup.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var url = directory
            try url.setResourceValues(values)
            return try await Wired.join(options: options)
        }
        joining = task
        do {
            let node = try await task.value
            // Someone may have disconnected meanwhile.
            guard joining == task else {
                await node.close()
                throw CancellationError()
            }
            joining = nil
            self.node = node
            state = .joined
            refresh()
            return node
        } catch {
            if joining == task {
                joining = nil
                state = .failed(error.localizedDescription)
            }
            throw error
        }
    }

    private func disconnect() async {
        joining = nil
        let old = node
        node = nil
        state = .idle
        await old?.close()
    }
}

/// The invite in the Keychain: it is a credential, and wired asks for it on every start.
enum Invite {
    private static var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "skybert.invite", kSecAttrAccount: "network"]
    }

    static func load() -> String? {
        var item: CFTypeRef?
        let query = query.merging([kSecReturnData: true]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ invite: String) throws {
        delete()
        let item = query.merging([
            kSecValueData: Data(invite.utf8), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 }
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func delete() { SecItemDelete(query as CFDictionary) }
}
