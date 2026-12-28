import SkybertKit
import SkybertViewer
import SwiftUI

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
            SessionOptions(session: session)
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
