import Foundation

public enum SkybertProtocol {
    /// Raised on changes older peers can't ignore. Unknown messages are skipped.
    public static let version = 1
}

/// The wired services a Mac listens on.
public enum Service: String, Codable, Sendable, CaseIterable {
    case control
    case video
    /// Software agents, which are allowed separately; see `AgentRequest`.
    case agent

    /// What viewing a computer takes.
    public static let viewing: [Service] = [.control, .video]

    public func target(on mac: String) -> String { "\(rawValue)@\(mac)" }

    public var frameLimit: Int {
        switch self {
        case .control: FrameStream.controlLimit
        // Screenshots are large too.
        case .video, .agent: FrameStream.videoLimit
        }
    }
}

public enum VideoCodec: String, Codable, Sendable {
    case hevc
    case h264
}

/// First message on the control stream.
public struct ClientHello: Codable, Sendable, Equatable {
    public var version: Int
    /// Links the control and video streams of one connection.
    public var session: UUID
    /// The client's screen, in pixels.
    public var screenWidth: Int
    public var screenHeight: Int
    public var codecs: [VideoCodec]
    public var video: VideoSettings

    public init(
        version: Int = SkybertProtocol.version, session: UUID = UUID(), screenWidth: Int, screenHeight: Int,
        codecs: [VideoCodec] = [.hevc, .h264], video: VideoSettings = VideoSettings()
    ) {
        self.version = version
        self.session = session
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.codecs = codecs
        self.video = video
    }
}

/// First message on the video stream, client to host. Everything after it goes the other way.
public struct VideoHello: Codable, Sendable, Equatable {
    public var session: UUID
    public init(session: UUID) { self.session = session }
}

public struct VideoSettings: Codable, Sendable, Equatable {
    public var maxFPS: Int
    /// Bits per second.
    public var maxBitrate: Int
    /// Send every pixel of a Retina display rather than one per point.
    public var retina: Bool

    public init(maxFPS: Int = 60, maxBitrate: Int = 25_000_000, retina: Bool = true) {
        self.maxFPS = maxFPS
        self.maxBitrate = maxBitrate
        self.retina = retina
    }

    /// Within what a host accepts, whatever the client asked for.
    public var clamped: VideoSettings {
        VideoSettings(
            maxFPS: min(max(maxFPS, 5), 120), maxBitrate: min(max(maxBitrate, 500_000), 100_000_000), retina: retina)
    }
}

public enum PointerButton: String, Codable, Sendable, CaseIterable {
    case left, right, middle
}

public enum InputEvent: Codable, Sendable, Equatable {
    /// In points from the top left of the display being shown.
    case pointer(x: Double, y: Double)
    /// Acts at the last pointer position.
    case button(PointerButton, down: Bool, clicks: Int)
    /// In pixels; positive `dy` moves the content down.
    case scroll(dx: Double, dy: Double)
    /// A USB HID keyboard usage, modifiers included.
    case key(usage: UInt16, down: Bool)
    case text(String)
}

public enum ClientMessage: Codable, Sendable, Equatable {
    case hello(ClientHello)
    case input(InputEvent)
    case clipboard(String)
    case selectDisplay(UInt32)
    case video(VideoSettings)
    /// The frame is on screen. The host paces by these.
    case displayed(epoch: UInt32, sequence: UInt32)
    /// Decoding failed; start over from a keyframe.
    case needsKeyframe
    /// `time` is the client's clock and comes back in the pong.
    case ping(time: Double)
}

public struct DisplayInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: UInt32
    public var name: String
    /// In points.
    public var width: Double
    public var height: Double
    /// Pixels per point.
    public var scale: Double

    public init(id: UInt32, name: String, width: Double, height: Double, scale: Double) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.scale = scale
    }
}

public enum SessionKind: String, Codable, Sendable {
    case loginWindow
    case user
}

public enum SessionState: Codable, Sendable, Equatable {
    case loginWindow
    case user(name: String)
    /// Between sessions (login, logout) or no agent is running. A `welcome` follows.
    case switching
}

public struct Welcome: Codable, Sendable, Equatable {
    public var version: Int
    public var state: SessionState
    public var displays: [DisplayInfo]
    public var activeDisplay: UInt32

    public init(
        version: Int = SkybertProtocol.version, state: SessionState, displays: [DisplayInfo], activeDisplay: UInt32
    ) {
        self.version = version
        self.state = state
        self.displays = displays
        self.activeDisplay = activeDisplay
    }
}

public struct CursorShape: Codable, Sendable, Equatable {
    public var png: Data
    /// In points.
    public var width: Double
    public var height: Double
    public var hotspotX: Double
    public var hotspotY: Double

    public init(png: Data, width: Double, height: Double, hotspotX: Double, hotspotY: Double) {
        self.png = png
        self.width = width
        self.height = height
        self.hotspotX = hotspotX
        self.hotspotY = hotspotY
    }
}

public enum HostMessage: Codable, Sendable, Equatable {
    /// Answers the hello, and comes again whenever another session takes over the screen.
    case welcome(Welcome)
    case displays([DisplayInfo], active: UInt32)
    case cursorShape(CursorShape)
    /// In points on the display being shown.
    case cursor(x: Double, y: Double)
    case clipboard(String)
    case state(SessionState)
    case pong(time: Double, hostTime: Double)
    /// Something the user should know, such as a missing permission.
    case problem(String)
    /// The host won't serve this client; it closes the stream next.
    case refused(String)
}

public enum Wire {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        try JSONEncoder().encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}
