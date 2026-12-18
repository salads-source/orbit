import Darwin
import Foundation
import OrbitCore
import os

/// A single authenticated control stream. A new epoch never replays requests.
public actor EngineClient {
    public typealias EventSink = @MainActor @Sendable (Incoming) -> Void
    private let sink: EventSink
    private var transport: UnixTransport?
    private var nextId = 0
    private nonisolated let link = OSAllocatedUnfairLock(initialState: false)
    public nonisolated var available: Bool { link.withLock { $0 } }
    private var authenticated = false {
        didSet { let live = authenticated; link.withLock { $0 = live } }
    }
    private var epoch = 0
    private var process: Process?
    private var stopping: Task<Void, Error>?
    private var stopped = false
    private var stopGeneration = 0
    #if ORBIT_ENGINE_TEST
        var managedPID: pid_t? { process?.processIdentifier }
    #endif
    private var input: FileHandle?
    private var reader: Task<Void, Never>?
    private struct Flight {
        let response: CheckedContinuation<Data, Error>
        let timer: Task<Void, Never>
    }
    private var pending = [Int: Flight]()

    public init(events: @escaping EventSink) { sink = events }

    public func start(_ configuration: EngineConfiguration) async throws -> Snapshot {
        guard process == nil, transport == nil else { throw IPCError.busy }
        let token = try EngineConfiguration.randomToken()
        let (child, stdin) = try configuration.launch(token: token)
        epoch += 1
        let current = epoch
        process = child
        input = stdin
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while child.isRunning, ContinuousClock.now < deadline {
                guard current == epoch else { throw IPCError.offline }
                try Task.checkCancellation()
                do {
                    let connection = try UnixTransport.connect(
                        path: configuration.socketPath,
                        child: child.processIdentifier)
                    try await attach(connection, token: token)
                    return try await call("snapshot", Empty(), as: Snapshot.self)
                } catch IPCError.offline where transport == nil {
                    try await Task.sleep(for: .milliseconds(60))
                }
            }
            throw child.isRunning ? IPCError.timedOut : IPCError.offline
        } catch {
            if epoch == current { disconnect() }
            throw error
        }
    }

    func attach(_ connection: UnixTransport, token: String) async throws {
        transport = connection
        let current = epoch
        reader = Task { [weak self, connection] in
            var lines = Lines()
            do {
                while !Task.isCancelled {
                    let chunk = try await connection.read()
                    for line in try lines.parse(chunk) {
                        guard let self else { return }
                        try await self.receive(line, from: current)
                    }
                }
            } catch {
                await self?.lost(epoch: current)
            }
        }
        let version = try await request(
            "hello", Hello(version: Brand.protocolVersion, token: token),
            as: Version.self, timeout: .seconds(3))
        guard version.version == Brand.protocolVersion, epoch == current else {
            throw IPCError.incompatible
        }
    }

    private func lost(epoch current: Int) async {
        guard current == epoch else { return }
        let notify = authenticated
        disconnect(force: stopping != nil)
        if notify { await sink(.disconnected) }
    }

    private func disconnect(force: Bool = false) {
        stopping = nil
        stopped = false
        epoch += 1
        transport?.close()
        transport = nil
        reader?.cancel()
        reader = nil
        authenticated = false
        for id in Array(pending.keys) { fail(id, error: IPCError.offline) }
        try? input?.close()
        input = nil
        if let child = process {
            if force {
                // Only the exact Process launched by this controller can be terminated.
                // A hung interpreter cannot run a signal handler or drain its stdin.
                Self.terminateUnresponsive(child)
            } else {
                Task.detached {
                    for _ in 0..<40 where child.isRunning {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    if child.isRunning { child.terminate() }
                    try? await Task.sleep(for: .seconds(1))
                    Self.terminateUnresponsive(child)
                }
            }
        }
        process = nil
    }

    private static func terminateUnresponsive(_ child: Process) {
        if child.isRunning, child.processIdentifier > 1 {
            _ = Darwin.kill(child.processIdentifier, SIGKILL)
        }
    }

    /// Independent of normal request capacity. Do not let cancelling a UI task
    /// cancel an emergency stop already dispatched to the owned child.
    func stopNow() async throws {
        guard authenticated else { throw IPCError.offline }
        if let stopping { return try await stopping.value }
        let current = epoch
        stopped = true
        stopGeneration += 1
        let work = Task(priority: .high) { [self] in
            guard current == epoch else { throw IPCError.offline }
            do {
                _ = try await request(
                    "stop", Empty(), as: Empty.self, timeout: .milliseconds(750), emergency: true)
            } catch {
                if current == epoch {
                    disconnect(force: true)
                    await sink(.disconnected)
                }
                throw error
            }
        }
        stopping = work
        defer { if epoch == current { stopping = nil } }
        try await work.value
    }

    func rearm() async throws {
        guard stopping == nil else { throw IPCError.busy }
        let current = epoch
        let attempt = stopGeneration
        _ = try await call("reset_stop", Empty(), as: Empty.self)
        guard current == epoch, stopping == nil, attempt == stopGeneration else {
            throw CancellationError()
        }
        stopped = false
    }

    public func shutdown() async {
        let current = epoch
        if authenticated {
            _ = try? await call("shutdown", Empty(), as: Empty.self, timeout: .seconds(1))
        }
        if current == epoch { disconnect() }
    }

    private func receive(_ data: Data, from current: Int) async throws {
        guard current == epoch else { throw IPCError.offline }
        let header = try Wire.decode(Envelope.self, data)
        guard header.jsonrpc == "2.0" else { throw IPCError.badFrame }
        if let id = header.id {
            guard header.method == nil else { throw IPCError.badFrame }
            guard let flight = pending.removeValue(forKey: id) else { return }
            flight.timer.cancel()
            if let error = header.error {
                flight.response.resume(
                    throwing: IPCError.rejected(error.code, String(error.message.prefix(512))))
            } else {
                if !authenticated {
                    guard let hello = try? Wire.decode(Response<Version>.self, data),
                        hello.result.version == Brand.protocolVersion
                    else {
                        flight.response.resume(throwing: IPCError.incompatible)
                        return
                    }
                    authenticated = true
                }
                flight.response.resume(returning: data)
            }
            return
        }
        guard authenticated, header.error == nil else { throw IPCError.badFrame }
        switch header.method {
        case "event":
            let message = try Wire.decode(Push<Event>.self, data)
            await sink(.snapshot(message.params.snapshot))
        case "native.request":
            let message = try Wire.decode(Push<NativeRequest>.self, data)
            await sink(.native(message.params))
        case "native.cancel":
            let message = try Wire.decode(Push<CancelRequest>.self, data)
            await sink(
                .cancelNative(message.params.taskId, willResume: message.params.willResume == true))
        default: throw IPCError.badFrame
        }
    }

    public func call<P: Encodable & Sendable, R: Decodable & Sendable>(
        _ method: String, _ params: P, as type: R.Type, timeout: Duration = .seconds(8)
    ) async throws -> R {
        guard authenticated else { throw IPCError.offline }
        if stopped
            && [
                "start", "current_tab", "resume", "approve", "followup", "bind_value", "learn",
                "play_workflow", "search_files", "inspect_file", "check_local_text", "suggest_goal",
                "preview_window", "find_site", "find_recordings",
            ]
            .contains(method)
        {
            throw IPCError.rejected(409, "Emergency stop is on.")
        }
        return try await request(method, params, as: type, timeout: timeout)
    }

    private func request<P: Encodable & Sendable, R: Decodable & Sendable>(
        _ method: String, _ params: P, as type: R.Type, timeout: Duration, emergency: Bool = false
    ) async throws -> R {
        guard let transport else { throw IPCError.offline }
        guard pending.count < 64 || emergency else { throw IPCError.busy }
        nextId += 1
        let id = nextId
        var frame = try Wire.encode(Outgoing(id: id, method: method, params: params))
        frame.append(10)
        let data = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Data, Error>) in
                let timer = Task {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    fail(id, error: IPCError.timedOut)
                }
                pending[id] = Flight(response: continuation, timer: timer)
                do {
                    try transport.submit(frame, emergency: emergency) { [weak self] in
                        Task { await self?.fail(id, error: CancellationError()) }
                    }
                } catch { fail(id, error: error) }
            }
        } onCancel: {
            Task { await self.fail(id, error: CancellationError()) }
        }
        do { return try Wire.decode(Response<R>.self, data).result } catch { throw IPCError.badFrame }
    }

    private func fail(_ id: Int, error: Error) {
        guard let flight = pending.removeValue(forKey: id) else { return }
        flight.timer.cancel()
        flight.response.resume(throwing: error)
    }
}
