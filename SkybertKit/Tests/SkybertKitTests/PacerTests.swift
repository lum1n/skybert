import Testing
@testable import SkybertKit

/// A link with a fixed rate and delay, and an unlimited buffer, as QUIC over a slow path looks.
private struct Link {
    var bitsPerSecond: Double
    var oneWay = 0.02
    private var freeAt = 0.0
    private(set) var acks: [(at: Double, sequence: UInt32, sent: Double)] = []

    init(bitsPerSecond: Double) { self.bitsPerSecond = bitsPerSecond }

    mutating func send(_ sequence: UInt32, bytes: Int, now: Double) {
        freeAt = max(freeAt, now) + Double(bytes * 8) / bitsPerSecond
        acks.append((freeAt + 2 * oneWay, sequence, now))
    }

    mutating func arrived(by now: Double) -> [(at: Double, sequence: UInt32, sent: Double)] {
        let n = acks.prefix { $0.at <= now }.count
        defer { acks.removeFirst(n) }
        return Array(acks.prefix(n))
    }
}

/// Runs a 60 fps source over the link; returns the frame delays and how many were sent in the last 5 s.
private func run(_ pacer: inout FramePacer, _ link: inout Link, from: Double, seconds: Double) -> (worst: Double, sent: Int) {
    var worst = 0.0, sent = 0
    for tick in 0..<Int(seconds * 60) {
        let now = from + Double(tick) / 60
        let settled = now > from + seconds - 5
        for ack in link.arrived(by: now) {
            pacer.displayed(ack.sequence, now: ack.at)
            if settled { worst = max(worst, ack.at - ack.sent) }
        }
        guard let frame = pacer.admit(now: now) else { continue }
        if settled { sent += 1 }
        // The encoder hits its bitrate; keyframes are ten times larger.
        let bytes = frame.bitrate / 8 / 60 * (frame.keyframe ? 10 : 1)
        pacer.written(frame.sequence, bytes: bytes)
        link.send(frame.sequence, bytes: bytes, now: now)
    }
    return (worst, sent)
}

@Suite struct PacerTests {
    @Test func reachesFullQualityOnAFastLink() {
        var pacer = FramePacer(maxBitrate: 25_000_000), link = Link(bitsPerSecond: 200_000_000)
        let result = run(&pacer, &link, from: 0, seconds: 20)
        #expect(pacer.bitrate == 25_000_000)
        #expect(result.sent >= 295)
        #expect(result.worst < 0.1)
    }

    @Test func settlesUnderASlowLink() {
        var pacer = FramePacer(maxBitrate: 25_000_000), link = Link(bitsPerSecond: 3_000_000)
        let result = run(&pacer, &link, from: 0, seconds: 30)
        #expect(pacer.bitrate < 4_000_000)
        #expect(result.worst < 0.35)
        #expect(result.sent > 150)
    }

    @Test func delayRecoversWhenTheLinkIsThrottledAndRestored() {
        var pacer = FramePacer(maxBitrate: 25_000_000), link = Link(bitsPerSecond: 100_000_000)
        _ = run(&pacer, &link, from: 0, seconds: 15)
        link.bitsPerSecond = 2_000_000
        let slow = run(&pacer, &link, from: 15, seconds: 30)
        #expect(slow.worst < 0.4)
        link.bitsPerSecond = 100_000_000
        let restored = run(&pacer, &link, from: 45, seconds: 40)
        #expect(restored.worst < 0.1)
        #expect(pacer.bitrate > 20_000_000)
    }

    @Test func nothingIsSentIntoAStalledLinkAndItResumesWithAKeyframe() {
        var pacer = FramePacer(maxBitrate: 10_000_000)
        let first = pacer.admit(now: 0)
        #expect(first?.keyframe == true)
        pacer.written(0, bytes: 1000)
        pacer.displayed(0, now: 0.03)
        var admitted = 0
        for tick in 1...300 {
            guard let frame = pacer.admit(now: 0.03 + Double(tick) / 60) else { continue }
            #expect(!frame.keyframe)
            pacer.written(frame.sequence, bytes: 1000)
            admitted += 1
        }
        #expect(admitted < 12)
        #expect(pacer.bitrate == 4_000_000)
        pacer.displayed(UInt32(admitted), now: 6)
        #expect(pacer.framesInFlight == 0)
        #expect(pacer.admit(now: 6.1)?.keyframe == true)
    }

    @Test func neverMoreThanTwoFramesAheadOfTheWriter() {
        var pacer = FramePacer(maxBitrate: 10_000_000)
        #expect(pacer.admit(now: 0) != nil && pacer.admit(now: 0.001) != nil)
        #expect(pacer.admit(now: 0.002) == nil)
        pacer.written(0, bytes: 10)
        #expect(pacer.admit(now: 0.003) != nil)
    }

    @Test func aDroppedKeyframeIsOwed() throws {
        var pacer = FramePacer(maxBitrate: 10_000_000)
        let admitted = pacer.admit(now: 0)
        let first = try #require(admitted)
        pacer.dropped(first)
        #expect(pacer.framesInFlight == 0)
        #expect(pacer.admit(now: 0.01)?.keyframe == true)
        #expect(pacer.admit(now: 0.02)?.keyframe == false)
    }

    @Test func onlyADroppedKeyframeIsOwed() throws {
        var pacer = FramePacer(maxBitrate: 10_000_000)
        #expect(pacer.admit(now: 0)?.keyframe == true)
        let admitted = pacer.admit(now: 0.01)
        pacer.dropped(try #require(admitted))
        #expect(pacer.framesInFlight == 1)
        #expect(pacer.admit(now: 0.02)?.keyframe == false)
    }

    @Test func aRequestedKeyframeIsSentOnce() {
        var pacer = FramePacer(maxBitrate: 10_000_000)
        _ = pacer.admit(now: 0)
        pacer.displayed(0, now: 0.01)
        pacer.requestKeyframe()
        #expect(pacer.admit(now: 0.02)?.keyframe == true)
        #expect(pacer.admit(now: 0.03)?.keyframe == false)
    }

    @Test func anAckCoversEarlierFramesAndRepeatsAreIgnored() {
        var pacer = FramePacer(maxBitrate: 10_000_000)
        for sequence in 0..<3 as Range<UInt32> {
            _ = pacer.admit(now: Double(sequence) / 100)
            pacer.written(sequence, bytes: 10)
        }
        pacer.displayed(1, now: 0.03)
        #expect(pacer.framesInFlight == 1)
        pacer.displayed(0, now: 0.04)
        pacer.displayed(1, now: 0.04)
        pacer.displayed(99, now: 0.04)
        #expect(pacer.framesInFlight == 1)
    }

    @Test func aLowerMaximumAppliesAtOnce() {
        var pacer = FramePacer(maxBitrate: 25_000_000)
        pacer.setMaxBitrate(2_000_000)
        #expect(pacer.bitrate == 2_000_000 && pacer.admit(now: 0)?.bitrate == 2_000_000)
        pacer.setMaxBitrate(1)
        #expect(pacer.bitrate == 500_000 && pacer.maxBitrate == 500_000)
        pacer.setMaxBitrate(25_000_000)
        #expect(pacer.bitrate == 500_000)  // climbs back only as acks allow
    }

    @Test func anIdleScreenDoesNotRaiseTheBitrate() {
        var pacer = FramePacer(maxBitrate: 50_000_000)
        let start = pacer.bitrate
        for tick in 0..<100 {
            let now = Double(tick)
            guard let frame = pacer.admit(now: now) else { continue }
            pacer.written(frame.sequence, bytes: 500)
            pacer.displayed(frame.sequence, now: now + 0.03)
        }
        #expect(pacer.bitrate == start)
    }
}
