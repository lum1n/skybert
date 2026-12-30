import Foundation

/// What runs over the daemon's Unix socket: agents, their channels, and the app.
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
    /// The app, managing the daemon.
    case admin
    /// The app, viewing another computer in the network. After a `DialAnswer.connected`, the
    /// connection is the stream to that computer.
    case dial(Service, on: String)
}

public enum DialAnswer: Codable, Sendable, Equatable {
    case connected
    case failed(String)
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
    /// Whether traffic goes straight there rather than through a relay; nil when there is none.
    public var isDirect: Bool?
    public var id: String { name }

    public init(name: String, isAnchor: Bool, isDirect: Bool? = nil) {
        self.name = name
        self.isAnchor = isAnchor
        self.isDirect = isDirect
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
    /// What the software agents on each device may do here. Nil from a service too old for them.
    public var agentRights: [String: Set<AgentRight>]?
    /// Those that did in the last minute.
    public var agentsActive: [String]?

    public init(
        name: String?, network: Network, members: [NetworkMember], allowed: [String], connected: [String],
        session: SessionKind?, permissions: Permissions?, agentRights: [String: Set<AgentRight>]? = nil,
        agentsActive: [String]? = nil
    ) {
        self.name = name
        self.network = network
        self.members = members
        self.allowed = allowed
        self.connected = connected
        self.session = session
        self.permissions = permissions
        self.agentRights = agentRights
        self.agentsActive = agentsActive
    }
}

public enum AdminRequest: Codable, Sendable, Equatable {
    case status
    /// With the key that name already has in the network, if the app joined with it before.
    case join(name: String, invite: String, key: Data? = nil)
    case leave
    case setAllowed([String])
    /// What the software agents on each device may do here; nothing on those left out.
    case setAgents([String: Set<AgentRight>])
    case requestPermissions
    /// The network's invite, to show a new device.
    case invite
    /// All the app needs to carry on as this computer once the service is gone.
    case identity
}

public enum AdminResponse: Codable, Sendable, Equatable {
    case status(HostStatus)
    case invite(String)
    case identity(NodeIdentity)
    case failed(String)
}
