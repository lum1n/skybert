import SkybertKit
import SwiftUI

/// The computers this Mac can view.
struct ComputersView: View {
    @Environment(HostModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if model.networkState == .notConfigured {
            Form {
                ProblemSection()
                SetupSection()
            }
            .formStyle(.grouped)
            .disabled(model.busy)
        } else if model.networkState != .joined {
            ContentUnavailableView {
                Label("Not Connected", systemImage: "network.slash")
            } description: {
                Text(model.summary)
            }
        } else if model.computers.isEmpty {
            ContentUnavailableView(
                "No Computers Yet", systemImage: "desktopcomputer",
                description: Text("Install Skybert on another Mac or a Linux computer and join it to the same network."))
        } else {
            Form {
                Section {
                    ForEach(model.computers) { computer in
                        LabeledContent {
                            Button("Connect") { openWindow(id: SessionWindow.id, value: computer.name) }
                        } label: {
                            Label(computer.name, systemImage: "desktopcomputer")
                            if let direct = computer.isDirect { Text(direct ? "Direct" : "Relayed") }
                        }
                    }
                } footer: {
                    Text("Every device in your network is listed. A computer lets this Mac in once “\(model.deviceName)” is allowed in Skybert there.")
                }
            }
            .formStyle(.grouped)
        }
    }
}
