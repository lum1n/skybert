import Foundation
import Testing
@testable import SkybertKit

@Suite struct FramingTests {
    @Test func roundTripsInAnyPieces() throws {
        let frames = [Data(), Data([1]), Data((0..<5000).map { UInt8($0 % 251) })]
        let wire = frames.reduce(Data()) { $0 + FrameStream.encode($1) }
        for size in [1, 2, 3, 7, 4096, wire.count] {
            var decoder = FrameDecoder(limit: 10_000)
            var out: [Data] = []
            var rest = wire
            while !rest.isEmpty {
                decoder.append(Data(rest.prefix(size)))
                rest = Data(rest.dropFirst(size))
                while let frame = try decoder.next() { out.append(frame) }
            }
            #expect(out == frames)
            #expect(!decoder.hasPartialFrame)
        }
    }

    @Test func refusesOversizedFramesFromTheHeaderAlone() {
        var decoder = FrameDecoder(limit: 100)
        decoder.append(Data([0, 0, 0, 101]))
        #expect(throws: FramingError.tooLarge(101)) { try decoder.next() }
        decoder = FrameDecoder(limit: 100)
        decoder.append(Data([0xFF, 0xFF, 0xFF, 0xFF]))
        #expect(throws: FramingError.self) { try decoder.next() }
    }

    @Test func survivesCompactingLargeBuffers() throws {
        var decoder = FrameDecoder(limit: 1 << 21)
        let frame = Data(repeating: 7, count: 700_000)
        for _ in 0..<4 { decoder.append(FrameStream.encode(frame)) }
        for _ in 0..<4 { #expect(try decoder.next() == frame) }
        #expect(try decoder.next() == nil)
    }

    @Test func endOfStreamInsideAFrameIsAnError() async throws {
        let (a, b) = MemoryStream.pair()
        try await a.write(FrameStream.encode(Data([1, 2])) + Data([0, 0]))
        a.close()
        let frames = FrameStream(b, limit: 100)
        #expect(try await frames.next() == Data([1, 2]))
        await #expect(throws: FramingError.truncated) { try await frames.next() }
    }
}

@Suite struct MessageTests {
    @Test func clientMessagesRoundTrip() throws {
        let messages: [ClientMessage] = [
            .hello(ClientHello(screenWidth: 2752, screenHeight: 2064)),
            .input(.pointer(x: 1.5, y: 2)), .input(.button(.right, down: true, clicks: 2)),
            .input(.scroll(dx: 0, dy: -3)), .input(.key(usage: 0xE3, down: true)), .input(.text("blåbær 🫐")),
            .clipboard("x"), .selectDisplay(3), .video(VideoSettings(maxFPS: 30)),
            .displayed(epoch: .max, sequence: 9), .needsKeyframe, .ping(time: 1.25),
        ]
        for message in messages {
            #expect(try Wire.decode(ClientMessage.self, from: Wire.encode(message)) == message)
        }
    }

    @Test func videoFramesRoundTrip() throws {
        let frame = VideoFrame(
            codec: .hevc, isKeyframe: true, display: 7, epoch: 0xDEAD_BEEF, sequence: 42, captureTime: 1234.5,
            parameterSets: [Data([1, 2]), Data(), Data(repeating: 9, count: 300)], data: Data([0, 0, 0, 1, 5]))
        #expect(try VideoFrame(decoding: frame.encoded()) == frame)
        // Slices don't start at index 0.
        #expect(try VideoFrame(decoding: (Data([0]) + frame.encoded()).dropFirst()) == frame)
    }

    @Test func everyTruncatedVideoHeaderIsRefused() {
        let whole = VideoFrame(
            codec: .h264, isKeyframe: true, display: 1, epoch: 1, sequence: 1, captureTime: 1,
            parameterSets: [Data([1, 2, 3])], data: Data()
        ).encoded()
        for n in 0..<whole.count {
            #expect(throws: VideoFrame.ParseError.self) { try VideoFrame(decoding: whole.prefix(n)) }
        }
    }

    @Test func unknownCodecsAreRefused() {
        var bytes = VideoFrame(
            codec: .hevc, isKeyframe: false, display: 1, epoch: 1, sequence: 1, captureTime: 1,
            parameterSets: [], data: Data([1])
        ).encoded()
        bytes[0] = 3
        #expect(throws: VideoFrame.ParseError.self) { try VideoFrame(decoding: bytes) }
    }

    @Test func settingsAreClamped() {
        let wild = VideoSettings(maxFPS: 100_000, maxBitrate: -5).clamped
        #expect(wild.maxFPS == 120 && wild.maxBitrate == 500_000)
        let opposite = VideoSettings(maxFPS: 0, maxBitrate: .max, retina: false).clamped
        #expect(opposite == VideoSettings(maxFPS: 5, maxBitrate: 100_000_000, retina: false))
    }
}

@Suite struct KeyTests {
    @Test func typedCharactersMapToTheirKeys() throws {
        func key(_ c: Character) throws -> UInt16? {
            KeyMap.virtualKey(for: try #require(KeyMap.usage(typing: c)).usage)
        }
        // Values from Carbon's Events.h.
        #expect(try key("a") == 0 && key("z") == 6 && key("m") == 46)
        #expect(try key("1") == 18 && key("0") == 29 && key(")") == 29)
        #expect(try key("-") == 27 && key("/") == 44 && key("?") == 44 && key("~") == 50)
        #expect(KeyMap.usage(typing: "A")?.shift == true && KeyMap.usage(typing: "a")?.shift == false)
        #expect(KeyMap.usage(typing: "å") == nil)
        for ascii in UInt8(32)...126 {
            #expect(KeyMap.usage(typing: Character(UnicodeScalar(ascii))) != nil, "\(ascii)")
        }
    }

    @Test func modifiersOnBothSidesAreRecognised() {
        for modifier in KeyMap.Modifier.allCases {
            let left = KeyMap.usage(for: modifier)
            #expect(KeyMap.modifier(for: left) == modifier && KeyMap.modifier(for: left + 4) == modifier)
            #expect(KeyMap.virtualKey(for: left) != nil && KeyMap.virtualKey(for: left + 4) != nil)
        }
        #expect(KeyMap.modifier(for: 0x04) == nil && KeyMap.modifier(for: KeyMap.capsLock) == nil)
    }

    @Test func releasesEverythingModifiersLast() {
        var held = HeldInputs()
        held.note(.key(usage: 0xE3, down: true))
        held.note(.key(usage: 0x04, down: true))
        held.note(.key(usage: 0x05, down: true))
        held.note(.key(usage: 0x05, down: false))
        held.note(.button(.left, down: true, clicks: 1))
        #expect(held.releaseAll() == [
            .button(.left, down: false, clicks: 1), .key(usage: 0x04, down: false), .key(usage: 0xE3, down: false),
        ])
        #expect(held.releaseAll().isEmpty)
    }
}

@Suite struct ConfigTests {
    @Test func savesPrivatelyAndLoads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")
        #expect(try HostConfig.load(from: url) == HostConfig())
        var config = HostConfig(name: "mac", invite: "wired1x", allowed: ["ipad"])
        try config.save(to: url)
        config.allowed = []
        try config.save(to: url)
        #expect(try HostConfig.load(from: url) == config)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["config.json"])
    }

    @Test func aDamagedFileIsAnErrorRatherThanAnEmptyConfig() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{\"name\":".utf8).write(to: url)
        #expect(throws: DecodingError.self) { try HostConfig.load(from: url) }
    }

    @Test func suggestsValidNames() {
        #expect(NodeName.suggestion(from: "Vegard’s iPad Pro (11\")", fallback: "x") == "vegards-ipad-pro-11")
        #expect(NodeName.suggestion(from: "Bærbar Å", fallback: "x").allSatisfy { $0.isASCII })
        #expect(NodeName.suggestion(from: "日本", fallback: "ipad") == "ipad")
        #expect(NodeName.suggestion(from: String(repeating: "a", count: 62) + " b", fallback: "x").count == 62)
        #expect(!NodeName.isValid("-a") && !NodeName.isValid("A") && !NodeName.isValid("") && NodeName.isValid("a-1"))
    }
}

@Suite struct ViewportTests {
    private func viewport() -> Viewport {
        var v = Viewport()
        v.setView(width: 1000, height: 1000)
        v.setRemote(width: 2000, height: 1000)
        return v
    }

    @Test func fitsAndCentres() {
        let v = viewport()
        #expect(v.scale == 0.5 && v.originX == 0 && v.originY == 250)
        #expect(v.pointerX == 1000 && v.pointerY == 500)
    }

    @Test func pointerStaysOnTheDisplay() {
        var v = viewport()
        v.movePointer(dx: 10_000, dy: -10_000)
        #expect(v.pointerX == 1999 && v.pointerY == 0)
    }

    @Test func pinchKeepsThePointUnderTheFingers() {
        var v = viewport()
        let before = v.remotePoint(x: 400, y: 500)
        v.pinch(by: 3, x: 400, y: 500)
        let after = v.remotePoint(x: 400, y: 500)
        #expect(abs(before.x - after.x) < 1e-6 && abs(before.y - after.y) < 1e-6)
        v.pinch(by: 0.001, x: 0, y: 0)
        #expect(v.zoom == 1 && v.originX == 0 && v.originY == 250)
    }

    @Test func panningStopsAtTheEdges() {
        var v = viewport()
        v.pan(dx: 100, dy: 100)
        #expect(v.originX == 0 && v.originY == 250)  // everything is visible already
        v.pinch(by: 4, x: 500, y: 500)
        v.pan(dx: 1e6, dy: 1e6)
        #expect(v.originX == 0 && v.originY == 0)
        v.pan(dx: -1e6, dy: -1e6)
        #expect(v.originX == 1000 - 2000 * v.scale && v.originY == 1000 - 1000 * v.scale)
    }

    @Test func aSmallerViewKeepsThePointerVisible() {
        var v = viewport()
        v.pinch(by: 4, x: 500, y: 500)
        v.setPointer(x: 1900, y: 900)
        v.setView(width: 1000, height: 400)  // the keyboard came up
        let p = v.viewPoint(x: v.pointerX, y: v.pointerY)
        #expect(v.pointerX == 1900 && v.pointerY == 900)
        #expect((0...1000).contains(p.x) && (0...400).contains(p.y))
    }

    @Test func anotherDisplayResetsTheZoomAndEmptySizesAreIgnored() {
        var v = viewport()
        v.pinch(by: 4, x: 0, y: 0)
        let before = v
        v.setView(width: 0, height: 500)
        v.setRemote(width: 500, height: 0)
        #expect(v == before)
        v.setRemote(width: 1000, height: 1000)
        #expect(v.zoom == 1 && v.pointerX == 500 && v.pointerY == 500 && v.originX == 0 && v.originY == 0)
    }

    @Test func zoomedPictureFollowsThePointer() {
        var v = viewport()
        v.pinch(by: 4, x: 500, y: 500)
        v.movePointer(dx: 5000, dy: 5000)
        let p = v.viewPoint(x: v.pointerX, y: v.pointerY)
        #expect((0...1000).contains(p.x) && (0...1000).contains(p.y))
        #expect(v.originX + 2000 * v.scale >= 1000 - 1e-6)
    }
}

@Suite struct ClockTests {
    @Test func forgetsOldPingsAndIgnoresImpossibleOnes() throws {
        var clock = ClockSync()
        clock.pong(sent: 2, hostTime: 0, received: 1)
        #expect(clock.offset == nil && clock.roundTrip == nil)
        clock.pong(sent: 0, hostTime: 50, received: 0)  // the quickest, but the clocks drift
        for i in 1...19 { clock.pong(sent: Double(i), hostTime: Double(i) + 100.5, received: Double(i) + 1) }
        #expect(clock.offset == 50)
        clock.pong(sent: 20, hostTime: 120.5, received: 21)
        #expect(clock.offset == 100 && clock.roundTrip == 1)
    }

    @Test func trustsTheQuickestPing() throws {
        var clock = ClockSync()
        #expect(clock.delay(from: 0, to: 0) == nil)
        clock.pong(sent: 0, hostTime: 100.4, received: 0.5)  // slow and lopsided
        clock.pong(sent: 1, hostTime: 101.01, received: 1.02)
        #expect(abs(try #require(clock.offset) - 100) < 1e-9)
        #expect(abs(try #require(clock.delay(from: 105, to: 5.05)) - 0.05) < 1e-9)
    }
}
