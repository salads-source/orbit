import Foundation
import OrbitCore
import OrbitIPC

extension GeneralCheck {
    func evaluate(_ entry: GeneralEntry, origin: String, provider: Provider) async throws
        -> GeneralResult
    {
        guard site.isRunning, live != mock.isRunning else { throw Failure.browser }
        let scratch = root.appending(path: entry.id)
        try privateFolder(scratch)
        let client = EngineClient { _ in }
        let start = ContinuousClock.now
        do {
            let first = try await client.start(.local(testDirectory: scratch))
            guard first.tasks.isEmpty, first.bindings.isEmpty, !first.browserConnected,
                !first.stopped
            else { throw Failure.target }
            var policy = Policy()
            policy.allowedOrigins = [origin]
            policy.allowedTargets = ["web"]
            var run = Start(
                goal: entry.goal, mode: .autonomous, target: "web", url: entry.url,
                headless: true, provider: provider, policy: policy, readOnly: entry.readOnly,
                ttlSeconds: 150)
            run.maxSteps = 10
            run.maxRetries = 0
            try run.applyCostLimit(budget.allowance())
            guard run.maxCostUsd != nil, run.decision == nil, run.verifyText == nil,
                !run.finishOnMatch, !run.keepReady, !run.allowWwwRedirect,
                site.isRunning, live != mock.isRunning
            else { throw Failure.target }
            let id = try await client.create(run)
            let (task, approvals) = try await waitForTask(client, id: id, entry: entry, origin: origin)
            let elapsed = start.duration(to: .now).components
            let usage = try GeneralUsage(task.metrics)
            try budget.settle(usage)
            trace("settled=\(entry.id) cumulative_usd=\(budget.estimatedUSD)")
            let journal = try await client.call("journal", Empty(), as: GeneralJournal.self)
            trace("journal_events=\(journal.entries.count) history=\(task.history.count)")
            let verified = try journal.verified(task)
            await client.shutdown()
            // The scoring file is inaccessible to the web client. It cannot
            // influence any model call or approval for this workspace.
            trace("verifying_independent_state=\(entry.id)")
            let evidence = try JSONDecoder().decode(
                GeneralPosition.self,
                from: Data(contentsOf: root.appending(path: entry.id + ".json")))
            return try GeneralResult(
                entry: entry, task: task, history: verified,
                approvals: approvals, usage: usage,
                elapsedMs: Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000),
                position: evidence, journalCount: journal.entries.count)
        } catch {
            try? await client.control(.stop)
            await client.shutdown()
            throw error
        }
    }

    private func waitForTask(_ client: EngineClient, id: String, entry: GeneralEntry, origin: String)
        async throws -> (Agent, [String])
    {
        let deadline = ContinuousClock.now.advanced(by: .seconds(140))
        var nonces = Set<String>()
        var approvals = [String]()
        var prior: GeneralUsage?
        var lastLogged: Double?
        var generation: Double?
        while site.isRunning, live != mock.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(60))
            let snapshot = try await client.snapshot()
            if let task = snapshot.tasks.first, task.id == id,
                let calls = task.metrics["combined_model_calls"]?.double, calls > 0,
                calls != lastLogged
            {
                record(task, for: entry)
                lastLogged = calls
            }
            guard !snapshot.stopped, !snapshot.browserConnected, snapshot.bindings.isEmpty,
                snapshot.tasks.count == 1, let task = snapshot.tasks.first, task.id == id,
                task.mode == .autonomous, task.target == "web", task.provider == "openai",
                task.goal == entry.goal,
                task.directScroll == nil, task.plannerScroll != true,
                task.metrics["screenshots_transmitted"]?.double == 0,
                task.metrics["retries"]?.double == 0, task.metrics["missing_usage"]?.double == 0,
                task.metrics["incomplete_usage"]?.double == 0
            else { throw Failure.target }
            if let view = task.preview {
                guard view["source"]?.string == "playwright",
                    view["origin"]?.string == origin, view["image"] == nil,
                    let version = view["generation"]?.double,
                    generation == nil || generation == version
                else { throw Failure.target }
                generation = version
            }
            let ended =
                task.state.isTerminal || task.state == .paused
                || (task.state == .waitingForUser && task.confirmation == nil)
            guard ended || task.confirmation != nil else { continue }
            if ended || task.confirmation.map({ !nonces.contains($0.nonce) }) == true {
                record(task, for: entry)
            }
            let usage = try GeneralUsage(task.metrics)
            // Interrupting a task deliberately discards its preview. Keep the
            // failure in the denominator. A missing preview can never earn a
            // pass, authorise a click, or bypass accounting for a model call.
            let interrupted = Self.stoppedWithoutReview(task.state, reviewing: task.confirmation != nil)
            guard generation != nil, task.preview != nil || interrupted,
                usage.cost <= GeneralBudget.limit - budget.charged
            else {
                trace("invalid_view_or_charge=\(entry.id) preview_present=\(task.preview != nil)")
                throw Failure.evidence
            }
            if ended { return (task, approvals) }
            guard let prompt = task.confirmation, !nonces.contains(prompt.nonce) else { continue }
            guard !entry.readOnly, task.state == .waitingForUser,
                usage.calls > (prior?.calls ?? 0), usage.inputTokens > (prior?.inputTokens ?? 0),
                usage.outputTokens > (prior?.outputTokens ?? 0),
                prompt.expiresAt > Date().timeIntervalSince1970,
                Self.matches(prompt, view: task.preview, origin: origin),
                site.isRunning, live != mock.isRunning
            else { throw Failure.approval }
            if live { try TrialAttribution.requirePlanner(prompt.proposedBy) }
            prior = usage
            nonces.insert(prompt.nonce)
            approvals.append(prompt.verb.rawValue)
            try await client.approve(id: id, nonce: prompt.nonce, allow: true)
        }
        throw Failure.timeout
    }

    static func stoppedWithoutReview(_ state: Agent.State, reviewing: Bool) -> Bool {
        !reviewing && [.paused, .failed, .cancelled].contains(state)
    }

    /// Approve a visible control only after the model chose it. No expected
    /// label, form value, page state, solution order or goal hints enter here.
    static func matches(_ prompt: Confirmation, view: JSONValue?, origin: String) -> Bool {
        guard view?["origin"]?.string == origin, view?["source"]?.string == "playwright",
            view?["image"] == nil, case .array(let rows) = view?["elements"]
        else { return false }
        let matches = rows.filter { row in
            guard let id = row["id"]?.string, !id.isEmpty, let role = row["role"]?.string,
                let text = row["text"]?.string
            else { return false }
            let label = String(text.unicodeScalars.prefix(160))
            let destination = " → web · \(origin) · \(role) “\(label)” (\(id))"
            switch prompt.verb {
            case .click:
                return ["button", "textbox"].contains(role)
                    && prompt.description == "Click" + destination
            case .type:
                return role == "textbox" && prompt.description.hasPrefix("Type “")
                    && prompt.description.hasSuffix("”" + destination)
            default: return false
            }
        }
        return matches.count == 1
    }

    /// The simulator deliberately cannot earn credit. Compare its independent
    /// wire counters against the full engine ledger, including attempted calls.
    func checkRehearsal(_ results: [GeneralResult]) throws {
        try Self.rejectUnsafeExamples()
        struct Counts: Decodable {
            let calls, input, output, streamed, clicks, types, asked: Int
        }
        let counters = try JSONDecoder().decode(
            Counts.self,
            from: Data(contentsOf: root.appending(path: "activity")))
        guard !live, mock.isRunning, counters.streamed > 0, counters.streamed < counters.calls,
            counters.clicks > 0, counters.types > 0,
            counters.asked == results.filter({ !$0.readOnly }).count,
            results.reduce(0, { $0 + $1.approvals }) == counters.clicks + counters.types,
            results.reduce(0, { $0 + $1.usage.calls }) == counters.calls,
            results.reduce(0, { $0 + $1.usage.inputTokens }) == counters.input,
            results.reduce(0, { $0 + $1.usage.outputTokens }) == counters.output,
            budget.charged == counters.input * 3 + counters.output * 18,
            results.allSatisfy({
                !$0.passed && $0.verifiedSteps > 0 && $0.attemptedSteps == $0.verifiedSteps
            }),
            results.filter(\.readOnly).allSatisfy({
                $0.state == "COMPLETED" && $0.answerCorrect == false && $0.approvals == 0
                    && $0.usage.calls == 1 && $0.verifiedSteps == 1
            }),
            results.filter({ !$0.readOnly }).allSatisfy({
                $0.state == "WAITING_FOR_USER" && $0.approvals == 1
            })
        else { throw Failure.evidence }
    }

    /// Independent negative controls. These run only in the offline rehearsal
    /// after all engines are closed, without contacting any provider.
    private static func rejectUnsafeExamples() throws {
        guard stoppedWithoutReview(.paused, reviewing: false),
            !stoppedWithoutReview(.completed, reviewing: false),
            !stoppedWithoutReview(.waitingForUser, reviewing: false),
            !stoppedWithoutReview(.paused, reviewing: true)
        else { throw Failure.evidence }
        let worst: [String: JSONValue] = [
            "llm_calls": .int(1), "combined_model_calls": .int(1),
            "input_tokens": .int(400_000), "output_tokens": .int(4096),
            "combined_tokens": .int(404_096), "incomplete_usage": .int(0),
            "missing_usage": .int(0), "retries": .int(0), "screenshots_transmitted": .int(0),
            "estimated_cost_usd": .number(0.318432),
            "combined_estimated_cost_usd": .number(0.318432),
        ]
        for key in worst.keys {
            var missing = worst
            missing.removeValue(forKey: key)
            guard (try? GeneralUsage(missing)) == nil else { throw Failure.evidence }
        }
        for key in ["missing_usage", "incomplete_usage", "retries", "screenshots_transmitted"] {
            var failed = worst
            failed[key] = .int(1)
            guard (try? GeneralUsage(failed)) == nil else { throw Failure.evidence }
        }
        let call = try GeneralUsage(worst)
        var ledger = GeneralBudget()
        guard try ledger.allowance() == 0.13 else { throw Failure.evidence }
        try ledger.settle(call)
        guard (try? ledger.allowance()) == nil, (try? ledger.settle(call)) == nil
        else { throw Failure.evidence }

        let site = "http://127.0.0.1:13001"
        let view: JSONValue = .object([
            "source": .string("playwright"), "origin": .string(site),
            "elements": .array([
                .object([
                    "role": .string("button"), "id": .string("sample"), "text": .string("Example"),
                ])
            ]),
        ])
        let destination = " → web · \(site) · button “Example” (sample)"
        let click = Confirmation(
            nonce: "a", description: "Click" + destination, verb: .click, expiresAt: 1)
        let type = Confirmation(
            nonce: "b", description: "Type “Text”" + destination, verb: .type, expiresAt: 1)
        let sample = GeneralPosition(passed: true, writes: 0, answer: "NE7RT")
        guard matches(click, view: view, origin: site),
            !matches(click, view: view, origin: site + "0"),
            !matches(type, view: view, origin: site),
            try sample.matches("Model response · ne7rt.") == true,
            try sample.matches("Model response · NE7RT and BU4JY") == false,
            try sample.matches("Model response · NE7RTZ") == false
        else { throw Failure.evidence }
    }
}
