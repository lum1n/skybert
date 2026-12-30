import Foundation
import SkybertDaemon
import SkybertKit
import SkybertLinux

// Skybert on Linux: the service that shares this user's desktop, and the commands that manage it.

let usage = """
    usage: skybert COMMAND

      setup [NAME]        create or find your network's server at exe.dev and join it
      join NAME [INVITE]  join an existing network; without INVITE, it is asked for
      invite              show the code to scan on a new device
      status              show the network, its devices and who may connect
      allow DEVICE...     let devices see and control this desktop
      allow --agents DEVICE... [--only see,read,click,type]
                          let software agents on those devices do so, with: skybert mcp;
                          with --only, no more than what it names
      deny DEVICE...      no longer let them, nor their agents
      deny --agents DEVICE...
                          no longer let their agents
      mcp                 give an agent on this computer the others, over MCP on standard input
      leave               leave the network
      check               test capturing and encoding this desktop
      serve               run the service (normally started by systemd)
    """

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func log(_ message: String) { FileHandle.standardError.write(Data((message + "\n").utf8)) }

// MARK: The service

func serve() async throws {
    // Taking over the socket would leave the other service running without one.
    guard (try? UnixSocket.connect(to: LocalPaths.socket)) == nil else { throw Failure("Skybert is already running.") }
    umask(0o077)
    let directory = URL(fileURLWithPath: LocalPaths.support)
    try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // Only this user can open the socket, and it is their desktop.
    let user = getuid()
    let core = try DaemonCore(directory: directory, access: .init { $0 == user }, rightsChanged: { granted in
        // Apps only describe themselves while this is on, and some look only when they start.
        AccessibilitySwitch.set(granted.contains(.read), directory: directory, log: log)
    }, log: log)
    let listener = try UnixListener(path: LocalPaths.socket, mode: 0o600) { socket in
        guard let user = try? socket.peerUserID() else { return socket.close() }
        Task { await core.serve(socket, user: user) }
    }
    await core.setConsoleUser(user)
    await core.start()
    let agent = AgentLink(kind: .user, backend: LinuxBackend()) {
        Permissions(screenRecording: true, accessibility: true)
    }
    while true {
        do { try await agent.run() } catch { log("agent: \(error.localizedDescription)") }
        try await Task.sleep(for: .seconds(1))
        _ = listener
    }
}

// MARK: Commands

func ask(_ request: AdminRequest) async throws -> AdminResponse {
    let response: AdminResponse
    do {
        response = try await AdminClient().request(request)
    } catch is SocketError {
        throw Failure("The service isn't running. Start it with: systemctl --user start skybert")
    }
    if case .failed(let why) = response { throw Failure(why) }
    return response
}

@discardableResult
func status(after request: AdminRequest = .status) async throws -> HostStatus {
    guard case .status(let status) = try await ask(request) else { throw Failure("The service gave an odd answer.") }
    return status
}

func describe(_ status: HostStatus) {
    switch status.network {
    case .notConfigured: print("Not in a network. Run: skybert setup")
    case .joining: print("Joining as \(status.name ?? "")…")
    case .joined: print("Joined as \(status.name ?? "")")
    case .failed(let why): print("Can't join: \(why)")
    }
    let present = status.members.filter { !$0.isAnchor }.map(\.name)
    let agents = status.agentRights ?? [:]
    for name in Set(present + status.allowed + agents.keys).sorted() {
        var notes = [status.allowed.contains(name) ? "allowed" : "not allowed"]
        if let rights = agents[name] {
            let names = AgentRight.allCases.filter(rights.contains).map(\.rawValue)
            notes.append("agents may \(names.joined(separator: "+"))")
        }
        if status.connected.contains(name) { notes.append("connected") }
        if status.agentsActive?.contains(name) == true { notes.append("agent active") }
        if !present.contains(name) { notes.append("not in the network") }
        print("  \(name): \(notes.joined(separator: ", "))")
    }
}

func join(name: String, invite: String) async throws {
    try await status(after: .join(name: name, invite: invite))
    for _ in 0..<60 {
        switch try await status().network {
        case .joined: return print("Joined as \(name).")
        case .failed(let why): throw Failure("Can't join: \(why)")
        case .joining, .notConfigured: try await Task.sleep(for: .seconds(1))
        }
    }
    throw Failure("This computer hasn't joined yet. It keeps trying; see: skybert status")
}

/// Without showing it: invites and keys are credentials.
func secret(_ prompt: String) throws -> String {
    guard isatty(STDIN_FILENO) == 1 else { return readLine() ?? "" }
    var old = termios()
    tcgetattr(STDIN_FILENO, &old)
    var hidden = old
    hidden.c_lflag &= ~tcflag_t(ECHO)
    // Terminals pass on at most 4095 characters of a line unless told not to collect them.
    hidden.c_lflag &= ~tcflag_t(ICANON)
    tcsetattr(STDIN_FILENO, TCSANOW, &hidden)
    defer {
        tcsetattr(STDIN_FILENO, TCSANOW, &old)
        print()
    }
    FileHandle.standardOutput.write(Data(prompt.utf8))
    return readLine() ?? ""
}

func setUp(name: String) async throws {
    try await status()
    print("Looking for your exe.dev account…")
    let runner: any ExeRunner
    if let ssh = await ExeSSHRunner.ifSignedIn() {
        runner = ssh
    } else {
        print("Approve a key for Skybert here, then paste it. It lasts a day and isn't stored.\n\n\(ExeDev.approvalPage)\n")
        guard let key = ExeDev.key(in: try secret("Key: ")) else {
            throw Failure("That isn't an exe.dev key. It starts with “exe1.”.")
        }
        runner = ExeHTTPSRunner(key: key)
    }
    let invite = try await ExeDev(runner: runner).setUp { step in
        switch step {
        case .looking: print("Looking for your server…")
        case .creating: print("Creating your server. This can take a few minutes…")
        case .installing: print("Setting up your server…")
        case .publishing: print("Checking that your server can be reached…")
        case .checking: break
        }
    }
    try await join(name: name, invite: invite)
    try await showInvite()
}

func showInvite() async throws {
    guard case .invite(let invite) = try await ask(.invite) else { return }
    // An argument would show up in the list of processes.
    let input = Pipe()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["qrencode", "-t", "ansiutf8"]
    process.standardInput = input
    process.standardError = FileHandle.nullDevice
    try process.run()
    try? input.fileHandleForWriting.write(contentsOf: Data(invite.utf8))
    try? input.fileHandleForWriting.close()
    process.waitUntilExit()
    if process.terminationStatus == 0 {
        print("Scan this in Skybert on your iPhone or iPad, then run: skybert allow DEVICE")
    } else {
        print("Paste this in Skybert on your iPhone or iPad, then run: skybert allow DEVICE\n\n\(invite)\n")
        print("Install qrencode to get a code to scan instead.")
    }
}

func change(_ arguments: [String], allow: Bool) async throws {
    let agentsOnly = arguments.first == "--agents"
    var devices = agentsOnly ? Array(arguments.dropFirst()) : arguments
    var rights = AgentRight.all
    if agentsOnly, allow, let i = devices.firstIndex(of: "--only") {
        let names = devices[(i + 1)...].first?.split(separator: ",").map(String.init) ?? []
        rights = Set(names.compactMap(AgentRight.init))
        guard !names.isEmpty, rights.count == Set(names).count else {
            throw Failure("After --only, name one or more of: see,read,click,type")
        }
        devices.removeSubrange(i...(i + 1))
    }
    guard !devices.isEmpty else { throw Failure("Which devices?") }
    if let wrong = devices.first(where: { !NodeName.isValid($0) }) { throw Failure("“\(wrong)” isn't a device name.") }
    func edited(_ names: [String]) -> [String] {
        (allow ? Set(names).union(devices) : Set(names).subtracting(devices)).sorted()
    }
    var now = try await status()
    // Denying a device leaves it nothing; allowing it doesn't let in its agents.
    if agentsOnly || !allow {
        var agents = now.agentRights ?? [:]
        for device in devices { agents[device] = allow ? rights : nil }
        now = try await status(after: .setAgents(agents))
    }
    if !agentsOnly { now = try await status(after: .setAllowed(edited(now.allowed))) }
    describe(now)
}

let arguments = Array(CommandLine.arguments.dropFirst())
let rest = Array(arguments.dropFirst())
let hostname = NodeName.suggestion(from: ProcessInfo.processInfo.hostName, fallback: "linux")
do {
    switch arguments.first {
    case "serve" where rest.isEmpty: try await serve()
    case "setup" where rest.count <= 1: try await setUp(name: rest.first ?? hostname)
    case "join" where rest.count == 2: try await join(name: rest[0], invite: rest[1])
    case "join" where rest.count == 1: try await join(name: rest[0], invite: try secret("Invite: "))
    case "invite" where rest.isEmpty: try await showInvite()
    case "status" where rest.isEmpty: describe(try await status())
    case "allow" where !rest.isEmpty: try await change(rest, allow: true)
    case "deny" where !rest.isEmpty: try await change(rest, allow: false)
    case "leave" where rest.isEmpty: describe(try await status(after: .leave))
    case "mcp" where rest.isEmpty: await MCPServer.run()
    case "check" where rest.isEmpty:
        let (report, passed) = await Check.run()
        print(report, terminator: "")
        exit(passed ? 0 : 1)
    default:
        log(usage)
        exit(2)
    }
} catch {
    log(error.localizedDescription)
    exit(1)
}
