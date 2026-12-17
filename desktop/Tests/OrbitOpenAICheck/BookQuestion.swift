import Foundation
import OrbitCore
import OrbitIPC

/// One real question on a public, signed-out page, with an independently
/// scored result. The expected facts are never in the planner's instruction.
@MainActor final class BookQuestion {
    typealias Failure = OrbitOpenAICheck.Failure
    static let preflight = "--check-public-book-page"
    static let paid = "--approve-single-book-question-usd-0.05"
    let origin = CatalogueCheck.origin
    let goal = "tell me the title and author of the book."
    let client = EngineClient { _ in }

    func run(live: Bool) async throws {
        let page = origin + "/ebooks/1342"
        guard
            try CommandIntent.parse("Open \(page) and \(goal)") == .website(url: page, instruction: goal)
        else { throw Failure.target }
        var provider = Provider()
        if live {
            trace("requesting_saved_credential")
            provider = try await OrbitOpenAICheck.approvedProfile(for: origin)
            guard provider.kind == .openai, provider.model == GeneralCheck.model, provider.stream,
                provider.structured, !provider.vision, provider.options == nil, provider.allowRemote,
                (provider.endpoint ?? "https://api.openai.com/v1") == "https://api.openai.com/v1",
                provider.inputUsdPerMillion == 0.75, provider.outputUsdPerMillion == 4.5
            else { throw Failure.settings }
            // 32 KiB of complete UTF-8 JSON + 4096 tokens of overhead + at
            // most 4096 output tokens, default tier. Reserve USD 0.04608.
            provider.maxRequestBytes = 32_768
        }
        let root = URL(fileURLWithPath: "/private/tmp/orbit-book-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        do {
            let initial = try await client.start(.local(testDirectory: root))
            guard !initial.stopped, initial.tasks.isEmpty, initial.bindings.isEmpty,
                !initial.browserConnected
            else { throw Failure.target }
            var policy = Policy()
            policy.allowedTargets = ["web"]
            policy.allowedOrigins = [origin]
            var request = Start(
                goal: live ? goal : "Read the visible text", mode: .autonomous, target: "web", url: page,
                headless: true,
                provider: provider, policy: policy, readOnly: !live, ttlSeconds: 100)
            request.keepReady = true
            request.maxRetries = 0
            request.maxSteps = 1
            try request.applyCostLimit(live ? 0.05 : nil)
            let start = ContinuousClock.now
            let id = try await client.create(request)
            try await verify(id, live: live)
            trace("passed elapsed=\(start.duration(to: .now))")
        } catch {
            await client.shutdown()
            throw error
        }
        await client.shutdown()
    }

    private func trace(_ message: String) {
        FileHandle.standardError.write(Data(("ORBIT_BOOK " + message + "\n").utf8))
    }

    private func verify(_ id: String, live: Bool) async throws {
        let stop = ContinuousClock.now.advanced(by: .seconds(85))
        while ContinuousClock.now < stop {
            try await Task.sleep(for: .milliseconds(70))
            let snapshot = try await client.snapshot()
            guard !snapshot.stopped, snapshot.bindings.isEmpty, !snapshot.browserConnected,
                snapshot.tasks.count == 1, let task = snapshot.tasks.first, task.id == id,
                task.target == "web",
                task.provider == (live ? "openai" : "mock"), task.confirmation == nil,
                task.mode == .autonomous
            else { throw Failure.target }
            guard task.state.isTerminal || [.paused, .waitingForUser].contains(task.state) else {
                continue
            }
            trace(
                "state=\(task.state.rawValue) receipts=\(task.history.count) calls=\(task.metrics["combined_model_calls"]?.double ?? -1)"
            )
            if live, let usage = try? GeneralUsage(task.metrics) {
                trace(
                    "input=\(usage.inputTokens) output=\(usage.outputTokens) estimate_usd=\(Double(usage.cost) / Double(GeneralBudget.units))"
                )
            }
            let journal = try await client.call("journal", Empty(), as: GeneralJournal.self)
            guard task.state == .waitingForUser, task.awaitingInstruction == true,
                task.preview?["origin"]?.string == origin,
                task.preview?["source"]?.string == "playwright",
                task.preview?["image"] == nil, case .array(let rows) = task.preview?["elements"],
                task.metrics["screenshots_transmitted"]?.double == 0, journal.entries.count == 2,
                try journal.verified(task) == [.read]
            else { throw Failure.evidence }
            func containsBoth(_ text: String) -> Bool {
                let normalized = text.lowercased().split { !$0.isLetter }.joined(separator: " ")
                return normalized.contains("pride and prejudice")
                    && (normalized.contains("jane austen") || normalized.contains("austen jane"))
            }
            guard containsBoth(rows.compactMap { $0["text"]?.string }.joined(separator: " ")) else {
                throw Failure.evidence
            }
            if live {
                let usage = try GeneralUsage(task.metrics)
                guard usage.calls == 1, usage.cost <= 200_000, task.goal == goal,
                    task.metrics["local_answer_reads"]?.double == 1,
                    task.summary.hasPrefix("Model response · "), containsBoth(task.summary)
                else { throw Failure.evidence }
            } else if task.metrics["combined_model_calls"]?.double != 0 {
                throw Failure.evidence
            }
            trace("page_verified=true answer_scored=\(live) verified_reads=1 writes=0 screenshots=0")
            return
        }
        throw Failure.timeout
    }
}
