import CoreImage.CIFilterBuiltins
import SkybertKit
import SwiftUI

struct MainView: View {
    @Environment(HostModel.self) private var model

    var body: some View {
        Form {
            if let problem = model.problem {
                Section { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            }
            ServiceSection()
            if let status = model.status {
                NetworkSection(status: status)
                if status.network == .joined { DevicesSection(status: status) }
                PermissionsSection(status: status)
            }
        }
        .formStyle(.grouped)
        .disabled(model.busy)
        .frame(width: 460)
        .frame(minHeight: 420)
    }
}

private struct ServiceSection: View {
    @Environment(HostModel.self) private var model

    var body: some View {
        Section {
            LabeledContent("Service") {
                if !model.isInstalled {
                    Button("Install…") { model.install() }
                } else {
                    if model.needsUpdate { Button("Update…") { model.install() } }
                    Button("Uninstall…", role: .destructive) { model.uninstall() }
                }
            }
        } footer: {
            Text(model.isInstalled
                ? model.summary
                : "The service runs in the background, so this Mac can be reached before anyone logs in.")
        }
    }
}

private struct NetworkSection: View {
    let status: HostStatus
    @Environment(HostModel.self) private var model
    @State private var name = NodeName.suggestion(from: Host.current().localizedName ?? "", fallback: "mac")
    @State private var invite = ""
    @State private var shownInvite: String?

    var body: some View {
        Section("Network") {
            if status.network == .notConfigured {
                TextField("Name of this Mac", text: $name)
                SecureField("Invite", text: $invite, prompt: Text("wired1…"))
                Button("Join") {
                    model.join(name: name, invite: invite)
                    invite = ""
                }
                .disabled(!NodeName.isValid(name) || invite.isEmpty)
            } else {
                LabeledContent("Name", value: status.name ?? "")
                if status.network == .joined {
                    Button("Show Invite Code…") { Task { shownInvite = await model.invite() } }
                }
                Button("Leave Network", role: .destructive) { model.leave() }
            }
        }
        .sheet(isPresented: Binding(get: { shownInvite != nil }, set: { if !$0 { shownInvite = nil } })) {
            InviteSheet(invite: shownInvite ?? "")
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
