#if !os(iOS)
import Foundation

/// exe.dev through the user's own ssh setup, for those who already use it: no key to approve.
public struct ExeSSHRunner: ExeRunner {
    /// nil unless ssh reaches an exe.dev account without asking anything.
    public static func ifSignedIn() async -> ExeSSHRunner? {
        let runner = ExeSSHRunner()
        guard let reply = try? await runner.run("ls --json"), reply.code == 0,
              (try? JSONSerialization.jsonObject(with: Data(reply.output.utf8))) is [String: Any]
        else { return nil }
        return runner
    }

    public func run(_ command: String) async throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // BatchMode also refuses a host ssh doesn't know yet.
        process.arguments = [
            "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=30", "exe.dev", command,
        ]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        // Read while it runs: a full pipe would stop it.
        async let out = Self.read(output)
        async let err = Self.read(errors)
        let code: Int32
        do {
            code = try await withCheckedThrowingContinuation { (done: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { done.resume(returning: $0.terminationStatus) }
                do { try process.run() } catch { done.resume(throwing: error) }
            }
        } catch {
            // Nothing will write to them, so end the reads.
            try? output.fileHandleForWriting.close()
            try? errors.fileHandleForWriting.close()
            throw error
        }
        return CommandResult(output: await out, errors: await err, code: Int(code))
    }

    private static func read(_ pipe: Pipe) async -> String {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                done.resume(returning: String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            }
        }
    }
}
#endif
