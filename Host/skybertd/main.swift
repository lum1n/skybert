import Foundation
import SkybertDaemon
import SkybertKit
import SystemConfiguration

// Root LaunchDaemon: owns the wired node, which so outlives logins and logouts, and routes
// clients to the skybert-agent of the session on screen.

func log(_ message: String) {
    FileHandle.standardError.write(Data("\(Date().formatted(.iso8601)) \(message)\n".utf8))
}

/// 0 at the login window, where the store reports no user or root as "loginwindow".
func consoleUser() -> UInt32 {
    var uid = uid_t(), gid = gid_t()
    guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid) as String?, name != "loginwindow" else { return 0 }
    return uid
}

/// Members of the admin group, which can administer this Mac anyway.
func isAdministrator(_ uid: UInt32) -> Bool {
    if uid == 0 { return true }
    guard let user = getpwuid(uid) else { return false }
    var count: Int32 = 64
    var groups = [Int32](repeating: 0, count: Int(count))
    while getgrouplist(user.pointee.pw_name, Int32(bitPattern: user.pointee.pw_gid), &groups, &count) == -1 {
        guard groups.count < 4096 else { return false }
        groups = [Int32](repeating: 0, count: groups.count * 2)
        count = Int32(groups.count)
    }
    return groups.prefix(Int(count)).contains(80)
}

guard getuid() == 0 else {
    log("skybertd runs as root, from its LaunchDaemon")
    exit(1)
}
umask(0o077)

let directory = URL(fileURLWithPath: LocalPaths.support).appendingPathComponent("state")
do {
    try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // getpwuid isn't thread-safe.
    let lookup = Locked(())
    let access = AgentRegistry.Access { uid in lookup.withLock { _ in isAdministrator(uid) } }
    let core = try DaemonCore(directory: directory, access: access, log: log)
    // Any user may connect; the daemon decides by who they are.
    let listener = try UnixListener(path: LocalPaths.socket, mode: 0o666) { socket in
        guard let user = try? socket.peerUserID() else { return socket.close() }
        Task { await core.serve(socket, user: user) }
    }
    await core.setConsoleUser(consoleUser())
    await core.start()
    while true {
        try await Task.sleep(for: .milliseconds(500))
        await core.setConsoleUser(consoleUser())
        _ = listener
    }
} catch {
    log("fatal: \(error.localizedDescription)")
    exit(1)
}
