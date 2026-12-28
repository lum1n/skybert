import SkybertKit
import SwiftUI

@main
struct HostApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = HostModel()

    var body: some Scene {
        Window("Skybert", id: "main") {
            MainView().environment(model)
        }
        .windowResizability(.contentSize)
        .commands {
            // It would open a session with nothing.
            CommandGroup(replacing: .newItem) {}
        }

        // One window per computer; opening one that is open brings it to the front.
        WindowGroup("Computer", id: SessionWindow.id, for: String.self) { $computer in
            if let computer { SessionWindow(computer: computer).environment(model) }
        }
        .defaultSize(width: 1280, height: 800)

        MenuBarExtra {
            MenuContent().environment(model)
        } label: {
            Label("Skybert", systemImage: model.status?.connected.isEmpty == false ? "display.and.arrow.down" : "display")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// It stays in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

private struct MenuContent: View {
    @Environment(HostModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let connected = model.status?.connected, !connected.isEmpty {
            Text("Viewing this Mac: \(connected.formatted())")
        } else {
            Text(model.summary)
        }
        Divider()
        if !model.computers.isEmpty {
            Menu("Connect to") {
                ForEach(model.computers) { computer in
                    Button(computer.name) { open { openWindow(id: SessionWindow.id, value: computer.name) } }
                }
            }
        }
        Button("Open Skybert…") { open { openWindow(id: "main") } }
        Button("Quit") { NSApplication.shared.terminate(nil) }
    }

    private func open(_ window: () -> Void) {
        window()
        NSApplication.shared.activate()
    }
}
