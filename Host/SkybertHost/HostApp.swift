import SwiftUI

@main
struct HostApp: App {
    @State private var model = HostModel()

    var body: some Scene {
        Window("Skybert", id: "main") {
            MainView().environment(model)
        }
        .windowResizability(.contentSize)

        MenuBarExtra {
            MenuContent().environment(model)
        } label: {
            Label("Skybert", systemImage: model.status?.connected.isEmpty == false ? "display.and.arrow.down" : "display")
        }
    }
}

private struct MenuContent: View {
    @Environment(HostModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let connected = model.status?.connected, !connected.isEmpty {
            Text("Connected: \(connected.formatted())")
        } else {
            Text(model.summary)
        }
        Divider()
        Button("Open Skybert…") {
            openWindow(id: "main")
            NSApplication.shared.activate()
        }
        Button("Quit") { NSApplication.shared.terminate(nil) }
    }
}
