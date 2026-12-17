import Foundation
import OrbitCore
import OrbitIPC

/// Developer-only one-game test. The engine and the practice site are disposable.
/// Neither the user's regular control socket nor their Chrome profile is involved.
@MainActor final class BoardCheck {
    typealias Failure = OrbitOpenAICheck.Failure
    static let rehearsal = "--rehearse-board"
    static let paidGame = "--approve-one-private-game"
    static let instruction =
        "play a 10 minute chess game as White against the computer. Start the game, then on each turn choose and click one legal move. Use the current position and try to win. Continue until the game ends."
    let live: Bool
    let root = URL(filePath: "/private/tmp/orbit-chess-\(UUID().uuidString)")
    let client = EngineClient { _ in }
    let board = Process()
    let rehearsal = Process()
    let files = FileManager.default
    let deadline = ContinuousClock.now.advanced(by: .seconds(1300))

    init(live: Bool) { self.live = live }

    func log(_ message: String) {
        FileHandle.standardOutput.write(Data((message + "\n").utf8))
    }

    func run() async throws {
        log(live ? "Paid private board · one game · no retries" : "Offline board rehearsal · no spend")
        try files.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try await start()
        } catch {
            await close()
            throw error
        }
        await close()
    }

    private func close() async {
        try? await client.control(.stop)
        try? Data().write(to: root.appending(path: "finish"))
        await client.shutdown()
        for child in [board, rehearsal] {
            for _ in 0..<60 where child.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
            if child.isRunning {
                child.terminate()
                for _ in 0..<60 where child.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
            }
        }
        if !board.isRunning && !rehearsal.isRunning { try? files.removeItem(at: root) }
    }

    private func launch(
        _ child: Process, executable: URL, arguments: [String], ready: String
    ) async throws -> String {
        child.executableURL = executable
        child.arguments = arguments + [root.path]
        child.environment = ProcessInfo.processInfo.environment.filter {
            ["PATH", "TMPDIR", "LANG", "LC_ALL"].contains($0.key)
        }
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        let marker = root.appending(path: ready)
        for _ in 0..<300 where child.isRunning {
            if files.fileExists(atPath: marker.path) {
                return try String(contentsOf: marker, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure.browser
    }

    private func start() async throws {
        let config = EngineConfiguration.local(testDirectory: root)
        let first = try await client.start(config)
        guard first.tasks.isEmpty, !first.browserConnected else { throw Failure.target }
        let server = config.projectRoot.appending(path: "fixtures/chess/server.mjs")
        let site = try await launch(
            board, executable: URL(filePath: "/usr/bin/env"), arguments: ["node", server.path],
            ready: "ready")
        guard
            site.range(
                of: #"^http://127\.0\.0\.1:[0-9]{1,5}/[a-f0-9]{32}/$"#, options: .regularExpression)
                != nil,
            let port = URLComponents(string: site)?.port, (1024...65535).contains(port),
            case .website(let address, let goal) = try CommandIntent.parse(
                "Open \(site) and \(Self.instruction)"),
            address == site, goal == Self.instruction,
            try position().choices == [BoardPosition.opening]
        else { throw Failure.target }
        let origin = "http://127.0.0.1:\(port)"
        let provider: Provider
        if live {
            log("Checking approved OpenAI profile. macOS may ask once for OrbitOpenAICheck.")
            provider = try await OrbitOpenAICheck.approvedProfile(for: origin)
        } else {
            let simulator = config.projectRoot.appending(path: "engine/tests/desktop_board_rehearsal.py")
            let endpoint = try await launch(
                rehearsal, executable: config.python, arguments: ["-I", "-B", simulator.path],
                ready: "model")
            guard let port = UInt16(endpoint), port > 1023 else { throw Failure.browser }
            var profile = Profile()
            profile.model = "board-rehearsal"
            profile.endpoint = "http://127.0.0.1:\(port)/v1"
            provider = try profile.configuration(
                .openai, key: "fixture-only-rehearsal", localOnly: true)
        }
        var policy = Policy()
        policy.allowedOrigins = [origin]
        policy.allowedTargets = ["web"]
        var task = Start(
            goal: Self.instruction, mode: .autonomous, target: "web", url: address,
            headless: true, provider: provider, policy: policy, ttlSeconds: 1240)
        task.maxSteps = 100
        task.maxRetries = 0
        task.maxTokens = 720000
        task.verifyText = "Game over"
        task.finishOnMatch = true
        // Leave more than $0.318432 for even a full 400k context plus 4,096 output
        // at the pinned standard rates. An incomplete response stops this run.
        if live { try task.applyCostLimit(0.60) }
        guard provider.vision == false, provider.allowRemote == live,
            board.isRunning, live != rehearsal.isRunning
        else { throw Failure.target }
        let id = try await client.create(task)
        try await audit(id: id, origin: origin, project: config.projectRoot)
    }
}
