import SkybertKit
import SkybertViewer
import SwiftUI

/// A window with another computer's screen.
struct SessionWindow: View {
    static let id = "session"

    let computer: String
    @Environment(HostModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var session: RemoteSession?
    @State private var activity: (any NSObjectProtocol)?
    @AppStorage("showsStats") private var showsStats = false

    var body: some View {
        ZStack {
            Color.black
            if let session {
                RemoteScreen(session: session)
                StatusOverlay(session: session, close: { dismiss() })
            }
        }
        .overlay(alignment: .topLeading) {
            if showsStats, let session { StatsOverlay(session: session).padding() }
        }
        .frame(minWidth: 480, minHeight: 300)
        .navigationTitle(computer)
        .toolbar {
            if let session {
                Menu("Session", systemImage: "ellipsis.circle") {
                    Button("Send Clipboard", systemImage: "doc.on.clipboard") { session.sendClipboard() }
                    SessionOptions(session: session)
                    Toggle("Show Statistics", isOn: $showsStats)
                }
            }
        }
        .onAppear {
            guard session == nil else { return }
            let new = RemoteSession(computer: computer, network: model)
            session = new
            new.start()
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Viewing \(computer)")
        }
        .onDisappear {
            session?.stop()
            session = nil
            activity.map(ProcessInfo.processInfo.endActivity)
            activity = nil
        }
    }
}
