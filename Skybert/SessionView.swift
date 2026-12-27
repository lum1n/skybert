import SkybertKit
import SwiftUI
import Wired

struct SessionView: View {
    @State var session: RemoteSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsKeyboard = false
    @AppStorage("showsStats") private var showsStats = false

    var body: some View {
        ScreenView(session: session, showsKeyboard: $showsKeyboard)
            .ignoresSafeArea()
            .overlay { StatusOverlay(session: session, close: close) }
            .overlay(alignment: .topLeading) {
                if showsStats { StatsOverlay(session: session).padding() }
            }
            .overlay(alignment: .topTrailing) { menu.padding() }
            .safeAreaInset(edge: .bottom) {
                if showsKeyboard { KeyBar(session: session) }
            }
            .background(.black)
            .statusBarHidden()
            .persistentSystemOverlays(.hidden)
            .onAppear {
                UIApplication.shared.isIdleTimerDisabled = true
                session.start()
            }
            .onDisappear {
                UIApplication.shared.isIdleTimerDisabled = false
                session.stop()
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active: session.start()
                case .background: session.enterBackground()
                default: break
                }
            }
    }

    private func close() {
        session.stop()
        dismiss()
    }

    private var menu: some View {
        Menu {
            Button(showsKeyboard ? "Hide Keyboard" : "Show Keyboard", systemImage: "keyboard") { showsKeyboard.toggle() }
            Button("Send Clipboard", systemImage: "doc.on.clipboard") { session.sendClipboard() }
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
            Toggle("Show Statistics", systemImage: "chart.xyaxis.line", isOn: $showsStats)
            Divider()
            Button("Disconnect", systemImage: "xmark.circle", role: .destructive, action: close)
        } label: {
            Label("Session", systemImage: "ellipsis.circle.fill")
                .labelStyle(.iconOnly)
                .font(.title)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.white)
        }
    }
}

private struct StatusOverlay: View {
    let session: RemoteSession
    let close: () -> Void

    var body: some View {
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
        case .connecting: waiting("Connecting to \(session.mac)…")
        case .switching: waiting("Switching sessions on \(session.mac)…")
        case .reconnecting(let why): waiting("Reconnecting to \(session.mac)…", detail: why)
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

private struct StatsOverlay: View {
    let session: RemoteSession

    var body: some View {
        let stats = session.stats
        VStack(alignment: .leading) {
            Text("\(stats.fps) fps  \(stats.size)")
            Text("\(stats.megabits, format: .number.precision(.fractionLength(1))) Mbit/s")
            Text("Delay \(milliseconds(stats.delay))")
            Text("Round trip \(milliseconds(stats.roundTrip))")
            Text(stats.path.map { $0 == .direct ? "Direct" : "Relayed" } ?? "No path")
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

/// Keys the on-screen keyboard lacks. Modifiers stay down until the next key.
private struct KeyBar: View {
    let session: RemoteSession

    var body: some View {
        ScrollView(.horizontal) {
            HStack {
                modifier(.control, "control", "Control")
                modifier(.option, "option", "Option")
                modifier(.command, "command", "Command")
                modifier(.shift, "shift", "Shift")
                Divider().frame(height: 24)
                key(KeyMap.escape, "escape", "Escape")
                key(KeyMap.tab, "arrow.right.to.line", "Tab")
                key(KeyMap.left, "arrow.left", "Left")
                key(KeyMap.down, "arrow.down", "Down")
                key(KeyMap.up, "arrow.up", "Up")
                key(KeyMap.right, "arrow.right", "Right")
            }
            .padding(.horizontal)
        }
        .scrollIndicators(.hidden)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func key(_ usage: UInt16, _ image: String, _ name: String) -> some View {
        Button(name, systemImage: image) { session.press(usage) }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
    }

    private func modifier(_ modifier: KeyMap.Modifier, _ image: String, _ name: String) -> some View {
        let held = session.stickyModifiers.contains(modifier)
        return Button(name, systemImage: image) { session.toggle(modifier) }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .tint(held ? .accentColor : .secondary)
            .accessibilityAddTraits(held ? .isSelected : [])
    }
}
