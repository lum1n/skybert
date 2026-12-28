import Foundation

/// What makes this computer the one its network knows. The network ties a name to the first key
/// that claims it, so the app and the service can only stand in for each other by passing this on.
public struct NodeIdentity: Codable, Sendable, Equatable {
    public var name: String
    public var invite: String
    /// nil for a name that hasn't been used from here.
    public var key: Data?

    public init(name: String, invite: String, key: Data?) {
        self.name = name
        self.invite = invite
        self.key = key
    }

    // wired's files in a node's state directory.
    private static func keyURL(_ name: String, in directory: URL) -> URL { directory.appendingPathComponent("\(name).key") }
    private static func stateURL(_ name: String, in directory: URL) -> URL { directory.appendingPathComponent("\(name).state") }

    public static func isValidKey(_ key: Data) -> Bool { key.count == 32 }

    public static func loadKey(for name: String, in directory: URL) -> Data? {
        guard NodeName.isValid(name) else { return nil }
        return (try? Data(contentsOf: keyURL(name, in: directory))).flatMap { isValidKey($0) ? $0 : nil }
    }

    /// Only while no node runs there under this name.
    public static func saveKey(_ key: Data, for name: String, in directory: URL) throws {
        guard NodeName.isValid(name), isValidKey(key) else { throw CocoaError(.fileWriteInvalidFileName) }
        guard loadKey(for: name, in: directory) != key else { return }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // It has the certificate of the key being replaced. wired fetches a new one.
        try? FileManager.default.removeItem(at: stateURL(name, in: directory))
        try PrivateFile.write(key, to: keyURL(name, in: directory))
    }

    public static func removeKey(for name: String, in directory: URL) {
        guard NodeName.isValid(name) else { return }
        try? FileManager.default.removeItem(at: keyURL(name, in: directory))
        try? FileManager.default.removeItem(at: stateURL(name, in: directory))
    }
}

enum PrivateFile {
    /// Replaces the file in one step; only the owner can read it at any point.
    static func write(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
        guard FileManager.default.createFile(
            atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
