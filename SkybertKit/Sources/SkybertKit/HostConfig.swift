import Foundation

/// What the daemon keeps on disk. Holds the invite, which is a credential: wired wants it on every start.
public struct HostConfig: Codable, Sendable, Equatable {
    public var name: String?
    public var invite: String?
    /// Device names that may connect. Nobody until the user says so.
    public var allowed: [String]

    public init(name: String? = nil, invite: String? = nil, allowed: [String] = []) {
        self.name = name
        self.invite = invite
        self.allowed = allowed
    }

    public static func load(from url: URL) throws -> HostConfig {
        guard FileManager.default.fileExists(atPath: url.path) else { return HostConfig() }
        return try JSONDecoder().decode(HostConfig.self, from: Data(contentsOf: url))
    }

    /// Replaces the file in one step; only the owner can read it at any point.
    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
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

public enum NodeName {
    /// wired's rule: 1-63 of a-z, 0-9 and inner dashes.
    public static func isValid(_ name: String) -> Bool {
        (1...63).contains(name.utf8.count) && !name.hasPrefix("-") && !name.hasSuffix("-")
            && name.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    /// A valid name close to `text`, such as "vegards-ipad" for "Vegard's iPad".
    public static func suggestion(from text: String, fallback: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        var name = ""
        for c in folded {
            if c.isASCII, c.isLetter || c.isNumber {
                name.append(c)
            } else if c != "'" && c != "\u{2019}", !name.isEmpty, name.last != "-" {
                name.append("-")
            }
        }
        name = String(name.prefix(63))
        while name.last == "-" { name.removeLast() }
        return isValid(name) ? name : fallback
    }
}
