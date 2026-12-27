import Foundation

/// Decides, before a captured picture is encoded, whether to send it, and at what bitrate.
///
/// wired has no datagrams, and a finished `write` only means QUIC has buffered the bytes, which
/// can be megabytes ahead of the network. So the client acknowledges every frame it shows, and
/// frames are skipped while acknowledgements lag. Skipping before the encoder keeps the
/// reference chain intact: a skipped frame never needs a keyframe to recover.
public struct FramePacer: Sendable {
    public struct Admission: Sendable, Equatable {
        public let sequence: UInt32
        public let keyframe: Bool
        public let bitrate: Int
    }

    /// Queueing delay allowed on top of the link's own round trip.
    static let budget = 0.1
    /// Queueing delay that counts as congestion.
    static let congested = 0.05
    /// A backlog this old means the link stalled.
    static let stall = 1.0
    static let baselineWindow = 10.0

    private struct InFlight: Sendable {
        let sequence: UInt32
        let admitted: Double
        var bytes: Int?
    }

    public private(set) var bitrate: Int
    public private(set) var maxBitrate: Int
    private let minBitrate = 500_000
    private var nextSequence: UInt32 = 0
    private var inFlight: [InFlight] = []
    private var needsKeyframe = true
    private var stalled = false
    /// Recent round trips; the smallest is the link without a queue.
    private var samples: [(time: Double, delay: Double)] = []
    private var congestedSince: Double?
    private var lastChange = 0.0
    private var acked: [(time: Double, bytes: Int)] = []

    public init(maxBitrate: Int) {
        self.maxBitrate = maxBitrate
        // Start low enough for a relayed link; clean links reach the maximum in seconds.
        bitrate = min(maxBitrate, 8_000_000)
    }

    public var framesInFlight: Int { inFlight.count }

    var baseline: Double? { samples.map(\.delay).min() }

    public mutating func setMaxBitrate(_ value: Int) {
        maxBitrate = max(value, minBitrate)
        bitrate = min(bitrate, maxBitrate)
    }

    public mutating func requestKeyframe() { needsKeyframe = true }

    /// Nil: skip this picture (and offer the latest one again when an ack arrives).
    public mutating func admit(now: Double) -> Admission? {
        if let oldest = inFlight.first {
            let age = now - oldest.admitted
            if age > Self.stall + (baseline ?? 0), !stalled {
                stalled = true
                needsKeyframe = true
                change(to: bitrate / 2, now: now)
            }
            if age > (baseline ?? 0.3) + Self.budget { return nil }
            // One frame encoding and one being written; more would be a queue of our own.
            if inFlight.lazy.filter({ $0.bytes == nil }).count >= 2 { return nil }
        }
        let admission = Admission(sequence: nextSequence, keyframe: needsKeyframe, bitrate: bitrate)
        inFlight.append(InFlight(sequence: nextSequence, admitted: now))
        nextSequence &+= 1
        needsKeyframe = false
        return admission
    }

    /// The encoder produced nothing for an admitted frame.
    public mutating func dropped(_ admission: Admission) {
        inFlight.removeAll { $0.sequence == admission.sequence }
        if admission.keyframe { needsKeyframe = true }
    }

    public mutating func written(_ sequence: UInt32, bytes: Int) {
        guard let i = inFlight.firstIndex(where: { $0.sequence == sequence }) else { return }
        inFlight[i].bytes = bytes
    }

    /// The client shows `sequence`, and so has every frame before it.
    public mutating func displayed(_ sequence: UInt32, now: Double) {
        guard let i = inFlight.firstIndex(where: { $0.sequence == sequence }) else { return }
        let delay = now - inFlight[i].admitted
        acked.append((now, inFlight[...i].reduce(0) { $0 + ($1.bytes ?? 0) }))
        acked.removeAll { $0.time < now - 1 }
        inFlight.removeFirst(i + 1)
        stalled = false
        samples.append((now, delay))
        samples.removeAll { $0.time < now - Self.baselineWindow }
        adapt(delay: delay - (baseline ?? delay), now: now)
    }

    private mutating func adapt(delay: Double, now: Double) {
        if delay > Self.congested {
            // A single large frame also queues for a moment; only a lasting queue counts.
            let since = congestedSince ?? now
            congestedSince = since
            if now - since > 0.25, now - lastChange > 0.3 { change(to: bitrate * 7 / 10, now: now) }
            return
        }
        congestedSince = nil
        // An idle screen says nothing about what the link can take.
        let sending = acked.reduce(0) { $0 + $1.bytes } * 8
        if bitrate < maxBitrate, now - lastChange > 0.5, sending > bitrate / 2 {
            change(to: bitrate * 11 / 10, now: now)
        }
    }

    private mutating func change(to value: Int, now: Double) {
        bitrate = min(max(value, minBitrate), maxBitrate)
        lastChange = now
    }
}
