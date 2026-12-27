import Foundation

/// Estimates how far the host's clock is ahead of ours from pings, trusting the quickest recent one.
public struct ClockSync: Sendable {
    private var samples: [(roundTrip: Double, offset: Double)] = []

    public init() {}

    public var offset: Double? { samples.min { $0.roundTrip < $1.roundTrip }?.offset }
    public var roundTrip: Double? { samples.map(\.roundTrip).min() }

    public mutating func pong(sent: Double, hostTime: Double, received: Double) {
        guard received >= sent else { return }
        samples.append((received - sent, hostTime - (sent + received) / 2))
        if samples.count > 20 { samples.removeFirst() }
    }

    /// Seconds between a host timestamp and a local one.
    public func delay(from hostTime: Double, to local: Double) -> Double? {
        offset.map { local + $0 - hostTime }
    }
}
