import Foundation

/// What the daemon keeps on disk. Holds the invite, which is a credential: wired wants it on every start.
public struct HostConfig: Codable, Sendable, Equatable {
    public var name: String?
    public var invite: String?
    /// Device names that may connect. Nobody until the user says so.
    public var allowed: [String]
    /// What the software agents on each device may do. Nil in files from before there were any.
    public var agentRights: [String: Set<AgentRight>]?

    public init(
        name: String? = nil, invite: String? = nil, allowed: [String] = [],
        agentRights: [String: Set<AgentRight>]? = nil
    ) {
        self.name = name
        self.invite = invite
        self.allowed = allowed
        self.agentRights = agentRights
    }

    /// The devices that may open a service.
    public func allowed(for service: Service) -> [String] {
        service == .agent ? (agentRights ?? [:]).keys.sorted() : allowed
    }

    public static func load(from url: URL) throws -> HostConfig {
        guard FileManager.default.fileExists(atPath: url.path) else { return HostConfig() }
        return try JSONDecoder().decode(HostConfig.self, from: Data(contentsOf: url))
    }

    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFile.write(encoder.encode(self), to: url)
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
