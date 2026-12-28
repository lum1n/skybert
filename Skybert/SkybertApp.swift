import SkybertViewer
import SwiftUI

@main
struct SkybertApp: App {
    @State private var network = Network()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if network.isConfigured { MacList() } else { SetupView() }
            }
            .environment(network)
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { network.resume() }
            }
        }
    }
}
