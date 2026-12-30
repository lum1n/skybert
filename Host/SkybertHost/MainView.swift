import CoreImage.CIFilterBuiltins
import SkybertKit
import SwiftUI

struct MainView: View {
    enum Pane { case computers, thisMac }

    @Environment(HostModel.self) private var model
    @State private var pane = Pane.computers

    var body: some View {
        TabView(selection: $pane) {
            ComputersView()
                .tabItem { Text("Computers") }
                .tag(Pane.computers)
            ThisMacView()
                .tabItem { Text("This Mac") }
                .tag(Pane.thisMac)
        }
        .padding()
        .frame(width: 500)
        .frame(minHeight: 460)
        .sheet(isPresented: Binding(get: { model.shownInvite != nil }, set: { if !$0 { model.shownInvite = nil } })) {
            InviteSheet(invite: model.shownInvite ?? "")
        }
    }
}

/// Sharing this Mac, and the network it is in.
private struct ThisMacView: View {
    @Environment(HostModel.self) private var model

    var body: some View {
        Form {
            ProblemSection()
            if model.networkState == .notConfigured { SetupSection() } else { NetworkSection() }
            ServiceSection()
            if let status = model.status {
                if status.network == .joined {
                    DevicesSection(status: status)
                    AgentsSection(status: status)
                }
                PermissionsSection(status: status)
            }
        }
        .formStyle(.grouped)
        .disabled(model.busy)
    }
}

struct ProblemSection: View {
    @Environment(HostModel.self) private var model

    var body: some View {
        if let problem = model.problem {
            Section { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
        }
    }
}

private struct ServiceSection: View {
    @Environment(HostModel.self) private var model

    var body: some View {
        Section {
            LabeledContent("Share this Mac") {
                if !model.isInstalled {
                    Button("Install…") { model.install() }
                } else {
                    if model.needsUpdate { Button("Update…") { model.install() } }
                    Button("Uninstall…", role: .destructive) { model.uninstall() }
                }
            }
        } footer: {
            if !model.isInstalled {
                Text("To let your other devices see and control this Mac, install the Skybert service. It runs in the background, so this Mac can be reached before anyone logs in. Viewing other computers doesn't need it.")
            } else if model.status == nil {
                Text("The service isn't running, or you aren't an administrator of this Mac.")
            } else {
                Text("The service is running. Only devices you turn on below can connect.")
            }
        }
    }
}

/// One button for a new network, and a way in for those who already have one.
struct SetupSection: View {
    @Environment(HostModel.self) private var model
    @State private var name = NodeName.suggestion(from: Host.current().localizedName ?? "", fallback: "mac")
    @State private var invite = ""

    var body: some View {
        Section {
            if let progress = model.progress {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress)
                }
            } else if model.needsKey {
                Text("In your browser, sign in to exe.dev and approve the key. Copy it, then come back and paste it here.")
                HStack {
                    // The system's own button may read the clipboard without asking.
                    PasteButton(payloadType: String.self) { texts in
                        let text = texts.first ?? ""
                        Task { @MainActor in model.setUp(name: name, pasted: text) }
                    }
                    Button("Open Browser Again") { model.openApprovalPage() }
                    Spacer()
                    Button("Cancel") { model.cancelSetUp() }
                }
            } else {
                Button("Set Up Skybert") { model.setUp(name: name) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .frame(maxWidth: .infinity)
                    .disabled(!NodeName.isValid(name))
                DisclosureGroup("Options") {
                    TextField("Name of this Mac", text: $name)
                    SecureField("Existing invite", text: $invite, prompt: Text("wired1…"))
                    Button("Join with Invite") {
                        model.join(name: name, invite: invite)
                        invite = ""
                    }
                    .disabled(!NodeName.isValid(name) || invite.isEmpty)
                }
            }
        } footer: {
            Text("Your devices find each other through a small server of your own. Skybert creates it on your exe.dev account, which needs a paid plan, or uses the one it made for another Mac.")
        }
    }
}

private struct NetworkSection: View {
    @Environment(HostModel.self) private var model

    var body: some View {
        Section("Network") {
            LabeledContent("Name", value: model.deviceName)
            if model.networkState == .joined {
                Button("Show Invite Code…") { model.showInvite() }
            }
            Button("Leave Network", role: .destructive) { model.leave() }
        }
    }
}

private struct InviteSheet: View {
    let invite: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            if let code { Image(nsImage: code).interpolation(.none).resizable().frame(width: 280, height: 280) }
            Text("Scan this with Skybert on your iPhone or iPad. Anyone who has it can join your network, so treat it like a password.")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(width: 340)
    }

    private var code: NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(invite.utf8)
        guard let image = filter.outputImage else { return nil }
        let representation = NSCIImageRep(ciImage: image)
        let result = NSImage(size: representation.size)
        result.addRepresentation(representation)
        return result
    }
}

private struct DevicesSection: View {
    let status: HostStatus
    @Environment(HostModel.self) private var model

    /// Approved devices stay listed after they leave the network, so they can be removed.
    private var names: [String] {
        Set(status.members.filter { !$0.isAnchor }.map(\.name)).union(status.allowed).sorted()
    }

    var body: some View {
        Section {
            if names.isEmpty { Text("No other devices have joined yet.").foregroundStyle(.secondary) }
            ForEach(names, id: \.self) { name in
                Toggle(isOn: Binding(
                    get: { status.allowed.contains(name) }, set: { model.setAllowed(name, $0) })
                ) {
                    Text(name)
                    if status.connected.contains(name) { Text("Connected") }
                }
            }
        } header: {
            Text("Devices")
        } footer: {
            Text("Devices you turn on can see and control this Mac, including the login window.")
        }
    }
}

private func title(_ right: AgentRight) -> String {
    switch right {
    case .see: "See the screen"
    case .read: "Read windows as text"
    case .click: "Click and scroll"
    case .type: "Type"
    }
}

/// Hidden until there are devices, and with a service too old for agents.
private struct AgentsSection: View {
    let status: HostStatus
    @Environment(HostModel.self) private var model

    private var names: [String] {
        Set(status.members.filter { !$0.isAnchor }.map(\.name)).union((status.agentRights ?? [:]).keys).sorted()
    }

    var body: some View {
        if let agents = status.agentRights, !names.isEmpty {
            Section {
                ForEach(names, id: \.self) { name in
                    let rights = agents[name] ?? []
                    Toggle(isOn: Binding(
                        get: { !rights.isEmpty }, set: { model.setAgents(name, $0 ? AgentRight.all : []) })
                    ) {
                        Text(name)
                        if status.agentsActive?.contains(name) == true { Text("Active") }
                    }
                    if !rights.isEmpty {
                        HStack(spacing: 12) {
                            ForEach(AgentRight.allCases, id: \.self) { right in
                                Toggle(title(right), isOn: Binding(
                                    get: { rights.contains(right) },
                                    set: { model.setAgents(name, $0 ? rights.union([right]) : rights.subtracting([right])) }))
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            } header: {
                Text("Agents")
            } footer: {
                Text("AI agents on devices you turn on can use this Mac while someone is logged in, as far as you let them.")
            }
        }
    }
}

private struct PermissionsSection: View {
    let status: HostStatus
    @Environment(HostModel.self) private var model

    var body: some View {
        Section("Permissions") {
            if let permissions = status.permissions {
                row("Screen Recording", permissions.screenRecording, pane: "Privacy_ScreenCapture")
                row("Accessibility", permissions.accessibility, pane: "Privacy_Accessibility")
                if !permissions.all { Button("Ask for Permissions…") { model.requestPermissions() } }
            } else {
                Text("The agent isn't running in this session.").foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ name: String, _ granted: Bool, pane: String) -> some View {
        LabeledContent(name) {
            if granted {
                Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("Open Settings…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
                }
            }
        }
    }
}
