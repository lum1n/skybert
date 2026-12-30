import Foundation

// What a software agent asks of a computer over `Service.agent`: one request per stream, one reply,
// and then the stream ends. Closing it before the reply stops what is still to be done.

public enum AgentRequest: Codable, Sendable, Equatable {
    case displays
    /// `region` is in points, `maxSide` in pixels. Without `display`, the first one.
    case screenshot(display: UInt32?, region: ScreenRegion?, maxSide: Int)
    /// Everything still held down afterwards is let go.
    case perform([AgentStep], display: UInt32)
    /// A window as text: the one with the keyboard, if none is named. With `find`, only what mentions it.
    case read(window: Int?, find: String?)
    /// On an element or window of an earlier `read`.
    case act(ElementAction, on: Int)
}

/// What a device's agents may do to a computer.
public enum AgentRight: String, Codable, Sendable, CaseIterable {
    /// Take screenshots.
    case see
    /// Read windows as text, as screen readers do.
    case read
    /// Move the pointer, click, drag and scroll, and press elements.
    case click
    /// Press keys, modifiers during a click included, and fill in elements.
    case type

    public static let all = Set(allCases)
}

extension AgentRequest {
    /// Everything that carrying this out takes.
    public var rights: Set<AgentRight> {
        switch self {
        // Where to point depends on their size.
        case .displays: []
        case .screenshot: [.see]
        case .read: [.read]
        case .act(.press, _): [.click]
        case .act(.setText, _): [.type]
        case .perform(let steps, _):
            Set(steps.compactMap { step in
                switch step {
                case .input(.pointer), .input(.button), .input(.scroll): .click
                case .input(.key), .input(.text): .type
                case .pause: nil
                }
            })
        }
    }
}

public enum AgentStep: Codable, Sendable, Equatable {
    case input(InputEvent)
    /// Seconds. Apps miss clicks and drags that take no time at all.
    case pause(Double)
}

public enum AgentReply: Codable, Sendable, Equatable {
    case displays([DisplayInfo])
    /// With every display there is, to choose another.
    case screenshot(Screenshot, of: UInt32, displays: [DisplayInfo])
    case text(ScreenText)
    case done
    case failed(String)
}

public struct ScreenRegion: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct Screenshot: Codable, Sendable, Equatable {
    public var png: Data
    /// In pixels.
    public var width: Int
    public var height: Int

    public init(png: Data, width: Int, height: Int) {
        self.png = png
        self.width = width
        self.height = height
    }
}

/// Which pixels of a display a screenshot shows, and how large it comes out.
public struct ScreenshotLayout: Sendable, Equatable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var outputWidth: Int
    public var outputHeight: Int

    /// `pixelWidth` and `pixelHeight` are the display's. Nil if nothing of `region` is on it.
    public init?(display: DisplayInfo, pixelWidth: Int, pixelHeight: Int, region: ScreenRegion?, maxSide: Int) {
        guard pixelWidth > 0, pixelHeight > 0, display.width > 0, display.height > 0 else { return nil }
        let region = region ?? ScreenRegion(x: 0, y: 0, width: display.width, height: display.height)
        func span(_ start: Double, _ length: Double, _ points: Double, _ pixels: Int) -> (Int, Int)? {
            let scale = Double(pixels) / points
            let low = min(max(start * scale, 0), Double(pixels)).rounded(.down)
            let high = min(max((start + length) * scale, 0), Double(pixels)).rounded(.up)
            return high - low >= 1 ? (Int(low), Int(high - low)) : nil
        }
        guard let (x, width) = span(region.x, region.width, display.width, pixelWidth),
              let (y, height) = span(region.y, region.height, display.height, pixelHeight)
        else { return nil }
        let scale = min(1, Double(min(max(maxSide, 16), 8192)) / Double(max(width, height)))
        (self.x, self.y, self.width, self.height) = (x, y, width, height)
        outputWidth = max(1, Int((Double(width) * scale).rounded()))
        outputHeight = max(1, Int((Double(height) * scale).rounded()))
    }
}

/// Serves agents in one login session, one request after another.
actor AgentServer {
    private let backend: any HostBackend
    private var last: Task<Void, Never>?
    private var presence: Task<Void, Never>?
    private var requests = 0

    static let maxSteps = 500
    static let maxPause = 1.0
    /// How long after a request to stay connected to the desktop, in case another follows.
    static let linger = 30.0

    init(backend: any HostBackend) { self.backend = backend }

    func serve(_ frames: FrameStream) async {
        guard let first = try? await frames.next() else { return }
        guard let request = try? Wire.decode(AgentRequest.self, from: first) else {
            return await answer(.failed("Skybert on that computer is too old for this. Update it."), on: frames)
        }
        let previous = last
        let work = Task { () -> AgentReply? in
            await previous?.value
            guard !Task.isCancelled else { return nil }
            return await self.handle(request)
        }
        last = Task { _ = await work.value }
        // Whoever asked has gone, or may no longer ask.
        let watch = Task {
            while (try? await frames.next()) != nil {}
            work.cancel()
        }
        if let reply = await work.value { await answer(reply, on: frames) }
        watch.cancel()
    }

    private func answer(_ reply: AgentReply, on frames: FrameStream) async {
        if let data = try? Wire.encode(reply) { try? await frames.write(data) }
    }

    private func handle(_ request: AgentRequest) async -> AgentReply {
        // Whatever the user allowed, it wasn't an agent logging in as them.
        if case .loginWindow = await backend.state() { return .failed("Nobody is logged in on that computer.") }
        stayConnected()
        do {
            switch request {
            case .read(let window, let find): return .text(try await backend.readScreen(window: window, find: find))
            case .act(let action, let id):
                try await backend.act(action, on: id)
                return .done
            case .displays, .screenshot, .perform: break
            }
            let displays = try await backend.displays()
            func find(_ id: UInt32?) throws -> DisplayInfo {
                guard let display = id.map({ id in displays.first { $0.id == id } }) ?? displays.first else {
                    throw DialError(displays.isEmpty ? "That computer has no display." : "That computer has no such display.")
                }
                return display
            }
            switch request {
            case .displays, .read, .act: return .displays(displays)
            case .screenshot(let id, let region, let maxSide):
                let display = try find(id)
                let picture = try await backend.screenshot(of: display, region: region, maxSide: maxSide)
                return .screenshot(picture, of: display.id, displays: displays)
            case .perform(let steps, let id):
                guard steps.count <= Self.maxSteps else { return .failed("That is too much at once.") }
                await perform(steps, display: try find(id).id)
                return .done
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func perform(_ steps: [AgentStep], display: UInt32) async {
        var held = HeldInputs()
        for step in steps {
            if Task.isCancelled { break }
            switch step {
            case .input(let event):
                held.note(event)
                backend.input(event, display: display)
            case .pause(let seconds):
                try? await Task.sleep(for: .seconds(min(max(seconds, 0), Self.maxPause)))
            }
        }
        for event in held.releaseAll() { backend.input(event, display: display) }
    }

    /// A backend keeps its connection to the desktop while someone listens to its events.
    private func stayConnected() {
        requests += 1
        let current = requests
        if presence == nil { presence = Task { [backend] in for await _ in backend.events() {} } }
        Task {
            try? await Task.sleep(for: .seconds(Self.linger))
            guard self.requests == current else { return }
            self.presence?.cancel()
            self.presence = nil
        }
    }
}
