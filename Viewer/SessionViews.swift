import SkybertKit
import SwiftUI

/// Which display to show, and how well. For a menu.
public struct SessionOptions: View {
    @Bindable var session: RemoteSession

    public init(session: RemoteSession) { self.session = session }

    public var body: some View {
        if session.displays.count > 1 {
            Picker("Display", systemImage: "display.2", selection: Binding(
                get: { session.activeDisplay }, set: { session.selectDisplay($0) })
            ) {
                ForEach(session.displays) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.menu)
        }
        Menu("Quality", systemImage: "slider.horizontal.3") {
            Toggle("Retina", isOn: $session.settings.retina)
            Picker("Frame Rate", selection: $session.settings.maxFPS) {
                ForEach([30, 60, 120], id: \.self) { Text("\($0) fps").tag($0) }
            }
            Picker("Bandwidth", selection: $session.settings.maxBitrate) {
                ForEach([5, 10, 25, 50], id: \.self) { Text("Up to \($0) Mbit/s").tag($0 * 1_000_000) }
            }
        }
    }
}

public struct StatusOverlay: View {
    let session: RemoteSession
    let close: () -> Void

    public init(session: RemoteSession, close: @escaping () -> Void) {
        self.session = session
        self.close = close
    }

    public var body: some View {
        switch session.status {
        case .connected:
            if let problem = session.problem {
                Text(problem)
                    .padding()
                    .background(.regularMaterial, in: .rect(cornerRadius: 12))
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding()
                    .allowsHitTesting(false)
            }
        case .connecting: waiting("Connecting to \(session.computer)…")
        case .switching: waiting("Switching sessions on \(session.computer)…")
        case .reconnecting(let why): waiting("Reconnecting to \(session.computer)…", detail: why)
        case .refused(let why):
            VStack(spacing: 12) {
                Text(why)
                Button("Close", action: close).buttonStyle(.borderedProminent)
            }
            .padding(24)
            .background(.regularMaterial, in: .rect(cornerRadius: 16))
        }
    }

    private func waiting(_ title: String, detail: String? = nil) -> some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(title)
            if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .allowsHitTesting(false)
    }
}

public struct StatsOverlay: View {
    let session: RemoteSession

    public init(session: RemoteSession) { self.session = session }

    public var body: some View {
        let stats = session.stats
        VStack(alignment: .leading) {
            Text("\(stats.fps) fps  \(stats.size)")
            Text("\(stats.megabits, format: .number.precision(.fractionLength(1))) Mbit/s")
            Text("Delay \(milliseconds(stats.delay))")
            Text("Round trip \(milliseconds(stats.roundTrip))")
            Text(stats.isDirect.map { $0 ? "Direct" : "Relayed" } ?? "No path")
        }
        .font(.caption.monospacedDigit())
        .padding(8)
        .background(.regularMaterial, in: .rect(cornerRadius: 8))
        .allowsHitTesting(false)
        .task {
            while !Task.isCancelled {
                session.updateStats()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func milliseconds(_ seconds: Double?) -> String {
        seconds.map { "\(Int(($0 * 1000).rounded())) ms" } ?? "–"
    }
}
