import AppKit
import SkybertAgent
import SkybertKit
import Wired
import WiredBridge

// LaunchAgent, one per login session and one in the login window: captures that session's screen
// and posts input to it.
//
//   skybert-agent                       serve the streams skybertd sends
//   skybert-agent standalone NAME DEVICE...
//                                       join wired itself (invite in WIRED_INVITE) and serve only
//                                       this session, without the daemon; for development
//   skybert-agent mcp                   give a software agent on this Mac the other computers in the
//                                       network, over MCP on standard input and output
//   skybert-agent probe [FILE]          report what this session allows
//   skybert-agent check-permissions     exit 0 if both permissions are granted

func log(_ message: String) {
    FileHandle.standardError.write(Data("\(Date().formatted(.iso8601)) \(message)\n".utf8))
}

/// Screen Recording granted while a process runs only shows in new ones, so ask a new one.
func grantedInNewProcess() -> Bool {
    guard let path = Bundle.main.executableURL else { return false }
    let process = Process()
    process.executableURL = path
    process.arguments = ["check-permissions"]
    guard (try? process.run()) != nil else { return false }
    process.waitUntilExit()
    return process.terminationStatus == 0
}

@MainActor func serveDaemon() {
    let backend = MacBackend()
    let link = AgentLink(
        kind: backend.kind, backend: backend, requestPermissions: AgentPermissions.request,
        permissions: { AgentPermissions.current })
    Task.detached {
        while true {
            do {
                try await link.run()
                log("the daemon closed the connection")
            } catch {
                log("no connection to the daemon: \(error)")
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }
    Task.detached {
        while !AgentPermissions.current.all {
            try? await Task.sleep(for: .seconds(5))
            if !AgentPermissions.current.all, grantedInNewProcess() {
                log("permissions granted; restarting to use them")
                exit(0)  // launchd starts it again
            }
        }
    }
}

@MainActor func serveStandalone(name: String, allowed: [String]) {
    let server = HostServer(backend: MacBackend())
    AgentPermissions.request()
    Task.detached {
        do {
            let state = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Skybert/standalone").path
            let node = try await Wired.join(options: JoinOptions(name: name, stateDir: state))
            log("joined as \(name), serving \(allowed.joined(separator: ", "))")
            try await withThrowingTaskGroup(of: Void.self) { group in
                for service in Service.viewing {
                    let listener = try node.listen(service: service.rawValue, allow: allowed)
                    group.addTask {
                        while let stream = try await listener.accept() {
                            log("\(service.rawValue) stream from \(stream.peerName())")
                            Task { await server.serve(WiredByteStream(stream), service: service, peer: stream.peerName()) }
                        }
                    }
                }
                try await group.waitForAll()
            }
        } catch {
            log("fatal: \(error.localizedDescription)")
            exit(1)
        }
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "check-permissions" { exit(AgentPermissions.current.all ? 0 : 1) }
if arguments == ["mcp"] {
    // No `await` out here: it would make all of this one async job, and `app.run()` below would then
    // keep the main queue from ever running anything else.
    Task.detached {
        await MCPServer.run()
        exit(0)
    }
    dispatchMain()
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
switch arguments.first {
case nil: serveDaemon()
case "standalone" where arguments.count >= 3:
    serveStandalone(name: arguments[1], allowed: Array(arguments[2...]))
case "probe":
    Task.detached {
        let report = await Probe.run()
        if arguments.count > 1 {
            try? report.write(toFile: arguments[1], atomically: true, encoding: .utf8)
        } else {
            print(report, terminator: "")
        }
        exit(0)
    }
default:
    log("usage: skybert-agent [standalone NAME DEVICE... | mcp | probe [FILE] | check-permissions]")
    exit(2)
}
app.run()
