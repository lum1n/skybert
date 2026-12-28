import Foundation
import Testing
@testable import SkybertKit

@Suite struct NodeIdentityTests {
    @Test func aKeyIsPrivateAndReplacesWhatBelongedToTheOldOne() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("skybert-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = Data(repeating: 1, count: 32), state = directory.appendingPathComponent("mac.state")
        #expect(NodeIdentity.loadKey(for: "mac", in: directory) == nil)
        try NodeIdentity.saveKey(key, for: "mac", in: directory)
        #expect(NodeIdentity.loadKey(for: "mac", in: directory) == key)
        let mode = try FileManager.default.attributesOfItem(atPath: directory.path + "/mac.key")[.posixPermissions]
        #expect((mode as? NSNumber)?.intValue == 0o600)

        try Data([1]).write(to: state)
        try NodeIdentity.saveKey(key, for: "mac", in: directory)
        #expect(FileManager.default.fileExists(atPath: state.path))
        try NodeIdentity.saveKey(Data(repeating: 2, count: 32), for: "mac", in: directory)
        #expect(!FileManager.default.fileExists(atPath: state.path))

        #expect(throws: (any Error).self) { try NodeIdentity.saveKey(Data([1]), for: "mac", in: directory) }
        #expect(throws: (any Error).self) { try NodeIdentity.saveKey(key, for: "../mac", in: directory) }
        NodeIdentity.removeKey(for: "mac", in: directory)
        #expect(NodeIdentity.loadKey(for: "mac", in: directory) == nil)
    }

    /// The app and the installed service can be of different versions.
    @Test func joinWithoutAKeyIsWhatOlderServicesKnow() throws {
        let old = Data(#"{"join":{"name":"mac","invite":"wired1x"}}"#.utf8)
        #expect(try JSONDecoder().decode(AdminRequest.self, from: old) == .join(name: "mac", invite: "wired1x"))
    }
}
