import SkybertKit
import SkybertViewer
import SwiftUI
import UIKit
import VisionKit

struct SetupView: View {
    @Environment(Network.self) private var network
    @State private var invite = ""
    @State private var name = NodeName.suggestion(from: UIDevice.current.name, fallback: "ipad")
    @State private var problem: String?
    @State private var joining = false
    @State private var scanning = false

    private var canJoin: Bool {
        invite.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("wired1") && NodeName.isValid(name) && !joining
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("wired1…", text: $invite)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if DataScannerViewController.isSupported {
                        Button("Scan Code", systemImage: "qrcode.viewfinder") { scanning = true }
                    }
                } header: {
                    Text("Invite")
                } footer: {
                    Text("On a Mac, open Skybert and choose Set Up Skybert. On Linux, run “skybert setup”. Either ends with a code to scan here.")
                }
                Section {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("This device")
                } footer: {
                    Text("Use a-z, 0-9 and dashes. You approve this name on the computer.")
                }
                Section {
                    Button(action: join) {
                        HStack {
                            Text("Join")
                            if joining {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(!canJoin)
                } footer: {
                    if let problem { Text(problem).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Skybert")
            .sheet(isPresented: $scanning) {
                InviteScanner { code in
                    invite = code
                    scanning = false
                }
                .ignoresSafeArea()
            }
        }
    }

    private func join() {
        joining = true
        problem = nil
        Task {
            defer { joining = false }
            do {
                try await network.configure(name: name, invite: invite)
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// Finds a wired invite in a QR code.
private struct InviteScanner: UIViewControllerRepresentable {
    let onInvite: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onInvite: onInvite) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        try? scanner.startScanning()
    }

    final class Coordinator: DataScannerViewControllerDelegate {
        let onInvite: (String) -> Void
        init(onInvite: @escaping (String) -> Void) { self.onInvite = onInvite }

        func dataScanner(
            _ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]
        ) {
            for case .barcode(let code) in items {
                guard let text = code.payloadStringValue, text.hasPrefix("wired1") else { continue }
                scanner.stopScanning()
                return onInvite(text)
            }
        }
    }
}
