import Darwin
import Foundation
import OrbitCore
import os

/// Writes are queued on a serial IO queue. The read task pulls one chunk at a time.
/// shutdown(2) unblocks both queues. Descriptor ownership ends with the final IO closure.
final class UnixTransport: @unchecked Sendable {
    private let fd: Int32
    private let readQueue = DispatchQueue(label: "orbit.ipc.in")
    private let writeQueue = DispatchQueue(label: "orbit.ipc.out", qos: .userInitiated)
    private struct State {
        var closed = false
        var pendingBytes = 0
        var generation = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(connected fd: Int32) {
        self.fd = fd
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { Darwin.close(fd) }

    static func connect(path: String, child: pid_t) throws -> UnixTransport {
        var address = sockaddr_un()
        guard !path.contains("\0"), path.utf8.count < MemoryLayout.size(ofValue: address.sun_path)
        else { throw IPCError.identity }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        _ = withUnsafeMutableBytes(of: &address.sun_path) { dest in
            path.utf8CString.withUnsafeBufferPointer { source in
                memcpy(dest.baseAddress!, source.baseAddress!, source.count)
            }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.offline }
        let transport = UnixTransport(connected: fd)
        let result = withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                Darwin.connect(fd, ptr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw IPCError.offline }
        // A competing same-user process must never receive the hello token.
        var uid = uid_t.max
        var gid = gid_t.max
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
            getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid == child
        else { throw IPCError.identity }
        return transport
    }

    func close() {
        state.withLock { current in
            if !current.closed {
                current.closed = true
                shutdown(fd, SHUT_RDWR)
            }
        }
    }

    func read() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            readQueue.async { [self] in
                var bytes = [UInt8](repeating: 0, count: 65536)
                var length = -1
                repeat { length = recv(fd, &bytes, bytes.count, 0) } while length < 0 && errno == EINTR
                if length > 0 {
                    continuation.resume(returning: Data(bytes.prefix(length)))
                } else {
                    continuation.resume(throwing: IPCError.offline)
                }
            }
        }
    }

    /// Emergency stop reserves one small frame. Ordinary writes that have not
    /// started are invalidated. A partial JSON line must finish or the socket closes.
    func submit(_ frame: Data, emergency: Bool = false, discarded: @escaping @Sendable () -> Void = {})
        throws
    {
        guard frame.count <= Brand.maxFrame, !emergency || frame.count < 1024 else {
            throw IPCError.badFrame
        }
        let ticket = try state.withLock { current in
            guard !current.closed else { throw IPCError.offline }
            let limit = Brand.maxFrame * 2 + (emergency ? 1024 : 0)
            guard current.pendingBytes + frame.count <= limit else { throw IPCError.busy }
            if emergency { current.generation += 1 }
            current.pendingBytes += frame.count
            return current.generation
        }
        writeQueue.async { [self] in
            defer { state.withLock { $0.pendingBytes -= frame.count } }
            guard state.withLock({ !$0.closed && ticket == $0.generation }) else {
                discarded()
                return
            }
            frame.withUnsafeBytes { bytes in
                var i = 0
                while i < bytes.count {
                    let n = send(fd, bytes.baseAddress!.advanced(by: i), bytes.count - i, 0)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { close(); return }
                    i += n
                }
            }
        }
    }
}

struct Lines {
    private var buffer = Data()
    mutating func parse(_ chunk: Data) throws -> [Data] {
        var output: [Data] = []
        var remaining = chunk[...]
        while let next = remaining.firstIndex(of: 10) {
            buffer.append(remaining[..<next])
            guard !buffer.isEmpty, buffer.count < Brand.maxFrame else { throw IPCError.badFrame }
            output.append(buffer)
            buffer = Data()
            remaining = remaining[remaining.index(after: next)...]
        }
        buffer.append(remaining)
        guard buffer.count < Brand.maxFrame else { throw IPCError.badFrame }
        return output
    }
}
