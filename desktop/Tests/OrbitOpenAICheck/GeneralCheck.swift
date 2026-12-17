import CryptoKit
import Foundation
import OrbitCore
import OrbitIPC

/// One pinned, opt-in comparison. No user-provided URLs, tasks, seed, model,
/// spending limits or credentials are accepted by this developer executable.
@MainActor final class GeneralCheck {
    typealias Failure = OrbitOpenAICheck.Failure
    static let rehearsal = "--rehearse-general"
    static let paid = "--approve-one-openai-comparison-usd-0.45"
    static let seed = 976962235
    static let model = "gpt-5.4-mini"
    static let frozen = "1f171d95b14a33b8e2b7ad95744ddf2ee09f1f3a09e468bbf76b7745b5d173fb"
    let live: Bool
    let root = URL(fileURLWithPath: "/private/tmp/orbit-unseen-\(UUID().uuidString)")
    let files = FileManager.default
    let site = Process()
    let mock = Process()
    var budget = GeneralBudget()

    init(live: Bool) { self.live = live }

    /// Only fixed stage names, numeric counters and validated synthetic test
    /// identifiers may be logged. Never write a request, reply or error object.
    func trace(_ text: String) {
        FileHandle.standardError.write(Data(("ORBIT_CHECK " + text + "\n").utf8))
    }

    func record(_ task: Agent, for entry: GeneralEntry) {
        let fields = [
            "llm_calls", "combined_model_calls", "input_tokens", "output_tokens",
            "combined_tokens", "estimated_cost_usd", "combined_estimated_cost_usd",
            "missing_usage", "incomplete_usage", "retries", "screenshots_transmitted",
        ].compactMap { key -> String? in
            guard let n = task.metrics[key]?.double, n.isFinite else { return nil }
            return "\(key)=\(n)"
        }
        trace("case=\(entry.id) state=\(task.state.rawValue) " + fields.joined(separator: " "))
    }

    func run() async throws {
        try privateFolder(root)
        do {
            let config = EngineConfiguration.local(testDirectory: root)
            let directory = config.projectRoot.appending(path: "benchmarks/unseen")
            try verifyFiles(directory)
            let manifest = try await launch(
                site, config: config, script: directory.appending(path: "server.py"),
                argument: String(Self.seed), marker: "ready")
            let entries = try JSONDecoder().decode([GeneralEntry].self, from: manifest)
            guard entries.count == 6, Set(entries.map(\.id)).count == entries.count,
                Set(entries.map(\.url)).count == entries.count,
                let port = URLComponents(string: entries[0].url)?.port, (1024...65535).contains(port)
            else { throw Failure.target }
            let origin = "http://127.0.0.1:\(port)"
            for entry in entries { try entry.validate(origin: origin) }
            let provider = try await checkedProvider(config, origin: origin)
            var results = [GeneralResult]()
            for entry in entries {
                try Task.checkCancellation()
                trace("start=\(entry.id) cumulative_usd=\(budget.estimatedUSD)")
                let result = try await evaluate(entry, origin: origin, provider: provider)
                let json = try JSONEncoder().encode(result)
                trace("case_result=" + String(decoding: json, as: UTF8.self))
                results.append(result)
            }
            if !live { try checkRehearsal(results) }
            try report(results)
            if live && !results.allSatisfy(\.passed) { throw Failure.evidence }
        } catch {
            await close()
            throw error
        }
        await close()
    }

    func privateFolder(_ folder: URL) throws {
        try files.createDirectory(
            at: folder, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
    }

    private func verifyFiles(_ folder: URL) throws {
        func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let bytes = try Data(contentsOf: folder.appending(path: "SHA256SUMS"))
        guard digest(bytes) == Self.frozen else { throw Failure.evidence }
        for line in String(decoding: bytes, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count == 2,
                try digest(Data(contentsOf: folder.appending(path: String(fields[1])))) == fields[0]
            else { throw Failure.evidence }
        }
    }

    private func launch(
        _ child: Process, config: EngineConfiguration, script: URL,
        argument: String, marker: String
    ) async throws -> Data {
        child.executableURL = config.python
        child.arguments = ["-I", "-B", script.path, root.path, argument]
        child.environment = ["LANG": "C"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        let file = root.appending(path: marker)
        for _ in 0..<240 where child.isRunning {
            if files.fileExists(atPath: file.path) { return try Data(contentsOf: file) }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw Failure.browser
    }

    private func close() async {
        try? Data().write(to: root.appending(path: "finish"), options: .atomic)
        for child in [site, mock] where child.isRunning {
            for _ in 0..<100 where child.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
            if child.isRunning { child.terminate() }
            for _ in 0..<100 where child.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
        }
        if !site.isRunning && !mock.isRunning { try? files.removeItem(at: root) }
    }

    private func checkedProvider(_ config: EngineConfiguration, origin: String) async throws -> Provider
    {
        let provider: Provider
        if live {
            guard site.isRunning, !mock.isRunning else { throw Failure.browser }
            provider = try await OrbitOpenAICheck.approvedProfile(for: origin)
            guard (provider.endpoint ?? "https://api.openai.com/v1") == "https://api.openai.com/v1"
            else { throw Failure.settings }
        } else {
            let marker = try await launch(
                mock, config: config,
                script: config.projectRoot.appending(path: "engine/tests/desktop_general_rehearsal.py"),
                argument: origin, marker: "model")
            guard let port = UInt16(String(decoding: marker, as: UTF8.self)),
                port > 1023, origin != "http://127.0.0.1:\(port)"
            else { throw Failure.browser }
            var local = Profile()
            local.model = Self.model
            local.inputUsdPerMillion = 0.75
            local.outputUsdPerMillion = 4.5
            local.endpoint = "http://127.0.0.1:\(port)/v1"
            provider = try local.configuration(.openai, key: "synthetic-only", localOnly: true)
            guard provider.endpoint == local.endpoint else { throw Failure.settings }
        }
        guard provider.kind == .openai, provider.model == Self.model,
            provider.inputUsdPerMillion == 0.75, provider.outputUsdPerMillion == 4.5,
            provider.allowRemote == live, provider.structured, !provider.vision, provider.options == nil
        else { throw Failure.settings }
        return provider
    }

    private func report(_ results: [GeneralResult]) throws {
        struct Report: Encodable {
            let rehearsal: Bool
            let seed: Int
            let fixtureSHA256: String
            let model: String
            let estimatedUSD: Double
            let passed: Int
            let total: Int
            let cases: [GeneralResult]
        }
        let value = Report(
            rehearsal: !live, seed: Self.seed, fixtureSHA256: Self.frozen,
            model: live ? Self.model : "local Responses fixture",
            estimatedUSD: live ? budget.estimatedUSD : 0,
            passed: results.filter(\.passed).count, total: results.count, cases: results)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        print("ORBIT_OPENAI_UNSEEN_RESULT " + String(decoding: data, as: UTF8.self))
    }
}
