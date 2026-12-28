import Foundation

/// What runs over the daemon's Unix socket: agents, their channels, and the menu bar app.
public enum LocalPaths {
    #if os(Linux)
    // One service per user, in their own directories.
    public static let support = directory("XDG_STATE_HOME", or: NSHomeDirectory() + "/.local/state") + "/skybert"
    public static let socket = directory("XDG_RUNTIME_DIR", or: "/run/user/\(getuid())") + "/skybert.sock"

    private static func directory(_ variable: String, or fallback: String) -> String {
        // The specification says to ignore relative paths.
        ProcessInfo.processInfo.environment[variable].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? fallback
    }
    #else
    public static let support = "/Library/Application Support/Skybert"
    public static let socket = "/var/run/skybert.sock"
    #endif
}

public struct Permissions: Codable, Sendable, Equatable {
    public var screenRecording: Bool
    public var accessibility: Bool

    public init(screenRecording: Bool, accessibility: Bool) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
    }

    public var all: Bool { screenRecording && accessibility }
}

/// First message on every connection to the daemon.
public enum LocalHello: Codable, Sendable, Equatable {
    /// An agent's command link. The daemon knows its user from the socket.
    case agent(SessionKind, Permissions)
    /// An agent answering `AgentCommand.open`.
    case channel(UUID)
    /// The menu bar app.
    case admin
}

public enum AgentCommand: Codable, Sendable, Equatable {
    /// Connect again with `LocalHello.channel(id)` and serve this client stream there.
    case open(UUID, Service, peer: String)
    /// Show the system's permission prompts.
    case requestPermissions
}

public enum AgentReport: Codable, Sendable, Equatable {
    case permissions(Permissions)
}

public struct NetworkMember: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    public var isAnchor: Bool
    public var id: String { name }

    public init(name: String, isAnchor: Bool) {
        self.name = name
        self.isAnchor = isAnchor
    }
}

public struct HostStatus: Codable, Sendable, Equatable {
    public enum Network: Codable, Sendable, Equatable {
        case notConfigured
        case joining
        case joined
        case failed(String)
    }

    public var name: String?
    public var network: Network
    public var members: [NetworkMember]
    public var allowed: [String]
    /// Devices connected now.
    public var connected: [String]
    /// The console session's agent; nil when none is running there.
    public var session: SessionKind?
    public var permissions: Permissions?

    public init(
        name: String?, network: Network, members: [NetworkMember], allowed: [String], connected: [String],
        session: SessionKind?, permissions: Permissions?
    ) {
        self.name = name
        self.network = network
        self.members = members
        self.allowed = allowed
        self.connected = connected
        self.session = session
        self.permissions = permissions
    }
}

public enum AdminRequest: Codable, Sendable, Equatable {
    case status
    case join(name: String, invite: String)
    case leave
    case setAllowed([String])
    case requestPermissions
    /// The network's invite, to show a new device.
    case invite
}

public enum AdminResponse: Codable, Sendable, Equatable {
    case status(HostStatus)
    case invite(String)
    case failed(String)
}
