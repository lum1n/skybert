import Foundation
import Observation
import Security
import SkybertKit
import Wired
import WiredBridge

/// This device's own place in the wired network.
@MainActor @Observable
public final class Network: Connector {
    public enum State: Equatable {
        case idle
        case joining
        case joined
        case failed(String)
    }

    public private(set) var state = State.idle
    /// Everything else in the network. It doesn't say which of them share their screen.
    public private(set) var computers: [NetworkMember] = []
    public private(set) var isConfigured: Bool
    public private(set) var deviceName: String
    private var node: WiredNode?
    private var joining: Task<WiredNode, Error>?
    /// Another program is about to be this device, which only one at a time can be.
    private var isReleased = false

    #if os(macOS)
    // Not in a container, so among other apps' folders.
    private let directory = URL.applicationSupportDirectory.appending(path: "Skybert/wired")
    #else
    private let directory = URL.applicationSupportDirectory.appending(path: "wired")
    #endif

    public init() {
        let name = UserDefaults.standard.string(forKey: "deviceName") ?? ""
        deviceName = name
        isConfigured = !name.isEmpty && Invite.load() != nil
    }

    public func configure(name: String, invite: String) async throws {
        let invite = invite.trimmingCharacters(in: .whitespacesAndNewlines)
        await disconnect()
        isReleased = false
        try Invite.save(invite)
        deviceName = name
        do {
            _ = try await connectedNode()
        } catch {
            Invite.delete()
            state = .idle
            if error.localizedDescription.contains("belongs to another key") {
                throw DialError("Another device in this network is called “\(name)”. Choose another name.")
            }
            throw error
        }
        UserDefaults.standard.set(name, forKey: "deviceName")
        isConfigured = true
    }

    public func forget() async {
        await disconnect()
        Invite.delete()
        UserDefaults.standard.removeObject(forKey: "deviceName")
        isConfigured = false
        computers = []
    }

    // MARK: Changing places with the service on a Mac

    /// Leaves the network to whoever gets this. `resume` takes it back, `forget` makes it final.
    public func release() async -> NodeIdentity? {
        guard isConfigured, let invite = node?.invite() ?? Invite.load() else { return nil }
        isReleased = true
        await disconnect()
        return NodeIdentity(name: deviceName, invite: invite, key: savedKey(for: deviceName))
    }

    /// Carries on as another program did, which must have stopped.
    public func adopt(_ identity: NodeIdentity) async throws {
        await disconnect()
        if let key = identity.key { try NodeIdentity.saveKey(key, for: identity.name, in: directory) }
        try Invite.save(identity.invite)
        UserDefaults.standard.set(identity.name, forKey: "deviceName")
        deviceName = identity.name
        isConfigured = true
        resume()
    }

    /// Kept after leaving a network, so that this device can come back under its name.
    public func savedKey(for name: String) -> Data? { NodeIdentity.loadKey(for: name, in: directory) }
    /// Once another program has it.
    public func removeKey(for name: String) { NodeIdentity.removeKey(for: name, in: directory) }

    public func invite() -> String? { node?.invite() }

    /// The app is in front again. iOS closes sockets of suspended apps, so check that the node still works.
    public func resume() {
        isReleased = false
        guard isConfigured else { return }
        Task { _ = try? await connectedNode() }
    }

    public func refresh() {
        guard let node else { return }
        // Anchors only run the network; a Mac could be one, but Skybert's Macs join as members.
        computers = node.members().filter { !$0.anchor && $0.name != deviceName }.map(\.name).sorted()
            .map { NetworkMember(name: $0, isAnchor: false, isDirect: isDirect(to: $0)) }
    }

    public func isDirect(to computer: String) -> Bool? { node?.path(node: computer).map { $0 == .direct } }

    /// Opens a stream to a computer, joining first if needed. A failed dial can mean the node didn't
    /// survive the background, so `rejoin` starts a new one.
    public func dial(_ service: Service, on computer: String) async throws -> any ByteStream {
        try await connectedNode().open(service, on: computer)
    }

    public func rejoin() async {
        await disconnect()
        _ = try? await connectedNode()
    }

    private func connectedNode() async throws -> WiredNode {
        if let node { return node }
        if let joining { return try await joining.value }
        guard !isReleased, let invite = Invite.load() else { throw CocoaError(.userCancelled) }
        state = .joining
        let options = JoinOptions(name: deviceName, invite: invite, stateDir: directory.path)
        let task = Task { [directory] () throws -> WiredNode in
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
