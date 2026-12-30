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

    @Test func settingsAreClamped() {
        let wild = VideoSettings(maxFPS: 100_000, maxBitrate: -5).clamped
        #expect(wild.maxFPS == 120 && wild.maxBitrate == 500_000)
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

    @Test func aFileFromBeforeAgentsStillLoads() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"allowed":["ipad"],"invite":"wired1x","name":"mac"}"#.utf8).write(to: url)
        let config = try HostConfig.load(from: url)
        #expect(config.allowed(for: .control) == ["ipad"] && config.allowed(for: .video) == ["ipad"])
        #expect(config.allowed(for: .agent).isEmpty)
    }

    @Test func suggestsValidNames() {
        #expect(NodeName.suggestion(from: "Vegard’s iPad Pro (11\")", fallback: "x") == "vegards-ipad-pro-11")
        #expect(NodeName.suggestion(from: "Bærbar Å", fallback: "x").allSatisfy { $0.isASCII })
        #expect(NodeName.suggestion(from: "日本", fallback: "ipad") == "ipad")
        #expect(NodeName.suggestion(from: String(repeating: "a", count: 62) + " b", fallback: "x").count == 62)
        #expect(!NodeName.isValid("-a") && !NodeName.isValid("A") && !NodeName.isValid("") && NodeName.isValid("a-1"))
    }
}

@Suite struct MacKeyboardTests {
    @Test func keysSurviveTheWayThroughMacCodes() {
        for iso in [false, true] {
            for usage in UInt16(0)...0xFF where usage != 0x32 {
                guard let key = KeyMap.virtualKey(for: usage, iso: iso) else { continue }
                #expect(KeyMap.usage(forVirtualKey: key, iso: iso) == usage)
            }
        }
        // The key below Escape is 50 on an American keyboard and 10 on a European one.
        #expect(KeyMap.usage(forVirtualKey: 50) == 0x35)
        #expect(KeyMap.usage(forVirtualKey: 10, iso: true) == 0x35)
    }

    @Test func modifiersAreToldApartAndNotLeftBehind() {
        var held = HeldInputs()
        #expect(held.modifierChanged(0xE1, isActive: true) == [.key(usage: 0xE1, down: true)])
        #expect(held.modifierChanged(0xE5, isActive: true) == [.key(usage: 0xE5, down: true)])
        #expect(held.modifierChanged(0xE1, isActive: true) == [.key(usage: 0xE1, down: false)])
        #expect(held.modifierChanged(0xE5, isActive: false) == [.key(usage: 0xE5, down: false)])
        // Released elsewhere: whatever is left of its kind goes too, and nothing is pressed.
        _ = held.modifierChanged(0xE3, isActive: true)
        #expect(held.modifierChanged(0xE7, isActive: false) == [.key(usage: 0xE3, down: false)])
        #expect(held.keys.isEmpty)
    }
}

@Suite struct ViewportTests {
    @Test func theMouseKeepsThePointerUnderIt() {
        var v = viewport()
        v.pinch(by: 3, x: v.viewWidth / 2, y: v.viewHeight / 2)
        for (x, y) in [(v.viewWidth / 2, v.viewHeight / 2), (v.viewWidth - 2, 3), (v.viewWidth - 2, 3), (5, v.viewHeight - 5)] {
            v.point(x: x, y: y)
            let shown = v.viewPoint(x: v.pointerX, y: v.pointerY)
            #expect(abs(shown.x - x) < 0.001 && abs(shown.y - y) < 0.001)
        }
        // Outside the picture, the nearest place on it.
        v.point(x: -500, y: 0)
        v.point(x: -5000, y: 0)
        #expect(v.pointerX == 0)
    }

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
    @Test func trustsTheQuickestPing() throws {
        var clock = ClockSync()
        #expect(clock.delay(from: 0, to: 0) == nil)
        clock.pong(sent: 0, hostTime: 100.4, received: 0.5)  // slow and lopsided
        clock.pong(sent: 1, hostTime: 101.01, received: 1.02)
        #expect(abs(try #require(clock.offset) - 100) < 1e-9)
        #expect(abs(try #require(clock.delay(from: 105, to: 5.05)) - 0.05) < 1e-9)
    }
}
