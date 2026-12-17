import Foundation
import OrbitCore
import OrbitIPC

extension OrbitOpenAICheck {
    @MainActor struct London {
        let client: EngineClient
        let root: URL
        let witness: Process
        private let deadline = ContinuousClock.now.advanced(by: .seconds(130))

        private func signal(_ name: String) throws {
            try Data().write(to: root.appending(path: name))
        }

        private func wait(_ name: String) async throws {
            while !FileManager.default.fileExists(atPath: root.appending(path: name).path) {
                guard witness.isRunning, ContinuousClock.now < deadline else { throw Failure.browser }
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        func run(_ provider: Provider?) async throws {
            try await wait("ready")
            let ready = try String(contentsOf: root.appending(path: "ready"), encoding: .utf8)
            let model: Provider
            if let provider {
                guard ready == "witness" else { throw Failure.target }
                model = provider
            } else {
                guard let port = UInt16(ready), port > 0 else { throw Failure.browser }
                var profile = Profile()
                profile.model = "synthetic-stream"
                profile.endpoint = "http://127.0.0.1:\(port)/v1"
                model = try profile.configuration(
                    .openai, key: "fixture-only-rehearsal", localOnly: true)
            }
            let selection = UUID().uuidString.lowercased()
            let (tab, created) = try await client.currentTab(
                allowedOrigins: [site], selectionID: selection)
            guard tab.origin == site, created else { throw Failure.target }
            try signal("pinned")
            try await wait("switched")
            var policy = Policy()
            policy.allowedOrigins = [site]
            policy.allowedTargets = [tab.target]
            var run = Start(
                goal: goal, mode: .background, target: tab.target, provider: model,
                policy: policy, ttlSeconds: 115)
            run.selectionId = selection
            run.maxSteps = 3
            run.maxRetries = 0
            run.maxTokens = 30000
            run.verifyText = result
            run.finishOnMatch = true
            if provider != nil { try run.applyCostLimit(0.10) }
            let id = try await client.create(run)
            try await audit(id, tab: tab)
            try await wait("verified")
        }

        private func audit(_ id: String, tab: TabBinding) async throws {
            var nonces = Set<String>()
            var witnessed = 0
            var calls = 0.0
            while witness.isRunning, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(75))
                let snapshot = try await client.snapshot()
                guard snapshot.bindings == [tab], snapshot.tasks.count == 1,
                    let task = snapshot.tasks.first, task.id == id, task.target == tab.target,
                    task.provider == "openai", task.mode == .background
                else { throw Failure.target }
                if let count = task.metrics["llm_calls"]?.double, count > calls {
                    calls = count
                    print("Planner call", count, "· verified browser steps", witnessed)
                }
                let stopped =
                    task.state.isTerminal || task.state == .paused
                    || (task.state == .waitingForUser && task.confirmation == nil)
                if stopped || task.confirmation.map({ !nonces.contains($0.nonce) }) == true {
                    if stopped { print("Final state", task.state.rawValue) }
                    for name in [
                        "input_tokens", "output_tokens", "combined_estimated_cost_usd",
                        "screenshots_transmitted", "retries", "local_completions", "total_ms",
                        "duplicates_blocked", "clarifications", "blocked_actions",
                        "unverified_completions", "conflicts", "incomplete_usage",
                    ] {
                        if let number = task.metrics[name]?.double { print(name, number) }
                    }
                }
                if stopped {
                    guard task.state == .completed, nonces.count == 3, task.history == checked,
                        task.metrics["llm_calls"]?.double == 3,
                        task.metrics["screenshots_transmitted"]?.double == 0,
                        task.metrics["local_completions"]?.double == 1
                    else { throw Failure.evidence }
                }
                if task.history.count > witnessed {
                    guard task.history.count == witnessed + 1, nonces.count == task.history.count,
                        task.history == Array(checked.prefix(task.history.count))
                    else { throw Failure.evidence }
                    try signal("step-\(witnessed)")
                    try await wait("checked-\(witnessed)")
                    print(checked[witnessed], "· independent browser check passed")
                    witnessed += 1
                }
                if task.state == .completed { return }
                guard let review = task.confirmation, !nonces.contains(review.nonce) else { continue }
                print("Proposed", review.verb.rawValue, "for step", witnessed + 1)
                guard witnessed == nonces.count, witnessed < checked.count,
                    case .array(let controls) = task.preview?["elements"],
                    task.preview?["origin"]?.string == site, task.preview?["source"]?.string == "chrome"
                else {
                    print("Refused a step without the expected observation")
                    throw Failure.approval
                }
                let verb = witnessed == 0 ? "Type “London”" : "Click"
                let role = witnessed == 0 ? "textbox" : "button"
                let label = ["Search: Aurora", "Search", "Load messages"][witnessed]
                let matches = controls.filter {
                    $0["text"]?.string == label && $0["role"]?.string == role
                }
                guard matches.count == 1, let element = matches[0]["id"]?.string,
                    review.verb.rawValue == (witnessed == 0 ? "type" : "click"),
                    review.description
                        == "\(verb) → \(tab.target) · \(site) · \(role) “\(label)” (\(element))"
                else {
                    print(
                        "Refused an unexpected proposal · expected", verb, "on", label,
                        "· matching controls", matches.count)
                    for name in ["Search: Aurora", "Search", "Load messages"]
                    where review.description.contains("“" + name + "”") {
                        print("Proposed control", name)
                    }
                    throw Failure.approval
                }
                // Both runs use the OpenAI adapter. The rehearsal substitutes a local transport.
                try TrialAttribution.requirePlanner(review.proposedBy)
                nonces.insert(review.nonce)
                try await client.approve(id: id, nonce: review.nonce, allow: true)
            }
            throw Failure.timeout
        }
    }
}
