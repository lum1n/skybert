import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct SocketError: Error, CustomStringConvertible, LocalizedError {
    public let operation: String
    public let code: Int32
    public var description: String { "\(operation): \(String(cString: strerror(code)))" }
    public var errorDescription: String? { description }

    static func last(_ operation: String) -> SocketError { SocketError(operation: operation, code: errno) }
}

/// A connected Unix socket. Reads and writes block on queues of their own.
public final class UnixSocket: ByteStream, @unchecked Sendable {
    private let fd: Int32
    private let readQueue = DispatchQueue(label: "skybert.socket.read")
    private let writeQueue = DispatchQueue(label: "skybert.socket.write")

    init(fd: Int32) {
        self.fd = fd
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    // The queued blocks hold self, so the descriptor outlives every call using it.
    deinit { _ = systemClose(fd) }

    public static func connect(to path: String) throws -> UnixSocket {
        let fd = try makeSocket()
        do {
            let result = try withAddress(path) { systemConnect(fd, $0, $1) }
            guard result == 0 else { throw SocketError.last("connect \(path)") }
        } catch {
            _ = systemClose(fd)
            throw error
        }
        return UnixSocket(fd: fd)
    }

    /// The user the other end runs as.
    public func peerUserID() throws -> UInt32 {
        #if canImport(Darwin)
        var uid = uid_t(), gid = gid_t()
        guard getpeereid(fd, &uid, &gid) == 0 else { throw SocketError.last("getpeereid") }
        return uid
        #else
        var credentials = [UInt32](repeating: 0, count: 3)  // struct ucred: pid, uid, gid
        var size = socklen_t(12)
        guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &size) == 0 else {
            throw SocketError.last("SO_PEERCRED")
        }
        return credentials[1]
        #endif
    }

    public func read(max: Int) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            readQueue.async { [self] in
                var data = Data(count: max)
                while true {
                    let n = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress, max, 0) }
                    if n < 0 && errno == EINTR { continue }
                    if n < 0 {
                        continuation.resume(throwing: SocketError.last("read"))
                    } else {
                        continuation.resume(returning: n == 0 ? nil : data.prefix(n))
                    }
                    return
                }
            }
        }
    }

    public func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writeQueue.async { [self] in
                #if canImport(Darwin)
                let flags: Int32 = 0
                #else
                let flags = Int32(MSG_NOSIGNAL)
                #endif
                let failure: SocketError? = data.withUnsafeBytes { bytes in
                    var sent = 0
                    while sent < bytes.count {
                        let n = send(fd, bytes.baseAddress! + sent, bytes.count - sent, flags)
                        if n < 0 && errno == EINTR { continue }
                        if n < 0 { return .last("write") }
                        sent += n
                    }
                    return nil
                }
                if let failure { continuation.resume(throwing: failure) } else { continuation.resume() }
            }
        }
    }

    public func close() { _ = shutdown(fd, Int32(SHUT_RDWR)) }

    fileprivate static func makeSocket() throws -> Int32 {
        #if canImport(Darwin)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { throw SocketError.last("socket") }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    fileprivate static func withAddress<R>(
        _ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> R
    ) throws -> R {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw SocketError(operation: "socket path \(path)", code: ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}

public final class UnixListener: @unchecked Sendable {
    private let fd: Int32
    private let queue = DispatchQueue(label: "skybert.socket.accept")
    private let source: DispatchSourceRead

    /// Listens at `path`, replacing a socket a dead process left there.
    public init(path: String, mode: UInt16, onAccept: @escaping @Sendable (UnixSocket) -> Void) throws {
        let fd = try UnixSocket.makeSocket()
        self.fd = fd
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler { _ = systemClose(fd) }
        source.setEventHandler {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            // BSD sockets inherit O_NONBLOCK from the listener.
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            onAccept(UnixSocket(fd: client))
        }
        do {
            unlink(path)
            guard try UnixSocket.withAddress(path, { bind(fd, $0, $1) }) == 0 else {
                throw SocketError.last("bind \(path)")
            }
            guard chmod(path, mode_t(mode)) == 0 else { throw SocketError.last("chmod \(path)") }
            guard listen(fd, 16) == 0 else { throw SocketError.last("listen \(path)") }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        } catch {
            source.resume()
            source.cancel()
            throw error
        }
        source.resume()
    }

    public func close() { source.cancel() }
    deinit { source.cancel() }
}

// `close` and `connect` are also method names above.
private func systemClose(_ fd: Int32) -> Int32 { close(fd) }
private func systemConnect(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 {
    connect(fd, address, length)
}
