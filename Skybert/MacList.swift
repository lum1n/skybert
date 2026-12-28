import SkybertKit
import SkybertViewer
import SwiftUI

struct MacList: View {
    @Environment(Network.self) private var network
    @State private var open: RemoteSession?
    @State private var confirmForget = false

    var body: some View {
        NavigationStack {
            List {
                if case .failed(let why) = network.state {
                    Section {
                        Text(why).foregroundStyle(.red)
                        Button("Try Again") { network.resume() }
                    }
                }
                Section {
                    ForEach(network.computers) { mac in
                        Button { open = RemoteSession(computer: mac.name, network: network) } label: {
                            LabeledContent {
                                if let direct = mac.isDirect { Text(direct ? "Direct" : "Relayed") }
                            } label: {
                                Label(mac.name, systemImage: "desktopcomputer")
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                } footer: {
                    Text("Every device in your network is listed. Approve “\(network.deviceName)” in Skybert on a computer to connect to it.")
                }
            }
            .overlay {
                if network.computers.isEmpty {
                    switch network.state {
                    case .joining: ProgressView("Joining…")
                    case .joined:
                        ContentUnavailableView(
                            "No Computers Yet", systemImage: "desktopcomputer",
                            description: Text("Install Skybert on a Mac or Linux computer and join it to the same network."))
                    default: EmptyView()
                    }
                }
            }
            .navigationTitle("Computers")
            .toolbar {
                Button("Leave Network", systemImage: "rectangle.portrait.and.arrow.right") { confirmForget = true }
            }
            .confirmationDialog("Leave this network?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Leave", role: .destructive) { Task { await network.forget() } }
            } message: {
                Text("You need the invite to join again.")
            }
            .task {
                while !Task.isCancelled {
                    network.refresh()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
        .fullScreenCover(item: $open) { SessionView(session: $0) }
    }
}
