#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    import Foundation
    import InteractionSupport
    import OrbitCore
    import OrbitIPC

    /// The user has authorised one clean solo exercise. Neither key choices nor
    /// a strategy are supplied by this harness. Only the first key uses a model.
    @MainActor final class DirectionTrial {
        typealias Failure = OrbitOpenAICheck.Failure
        private let origin = "https://acelisweaven.github.io"
        private let client = EngineClient { _ in }
        private let steps = 10

        func run(live: Bool) async throws {
            let fm = FileManager.default
            let root = URL(filePath: "/private/tmp/orbit-x-\(UUID().uuidString)")
            try fm.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: root) }
            let config = EngineConfiguration.local(testDirectory: root)
            let camera = try TrialCamera(root: root, config: config, live: live, directions: true)
            let folder = camera.base.appending(path: "directions")
            try fm.createDirectory(
                at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data().write(to: folder.appending(path: "events.jsonl"))
            do {
                let initial = try await client.start(camera.engine)
                guard initial.tasks.isEmpty, !initial.stopped, !initial.browserConnected,
                    initial.bindings.isEmpty
                else { throw Failure.target }
                let consent = live ? try LunaConsent.load(.browser([origin])) : nil
                let settings = consent?.settings ?? Preferences()
                var provider = Provider()
                if let consent {
                    provider = try await OrbitOpenAICheck.approvedProfile(for: origin, consent: consent)
                    guard provider.model == OrbitOpenAICheck.luna, provider.kind == .openai,
                        !provider.vision, provider.structured, provider.options == nil
                    else { throw Failure.settings }
                    provider.maxRequestBytes = 16_384
                    var options = VendorOptionsPayload(kind: .openai)
                    options.effort = "medium"
                    provider.options = options
                }
                var policy = Policy(
                    categories: settings.categories.union(Preferences().categories).sorted(),
                    shareImage: false)
                policy.allowedOrigins = [origin]
                policy.allowedTargets = ["web"]
                var request = Start(
                    goal: live ? "Play Arrow Hero" : "Open website", mode: .autonomous, target: "web",
                    url: origin + "/arrow-hero/", headless: true, provider: provider, policy: policy,
                    readOnly: false, ttlSeconds: min(90, settings.ttlMinutes * 60))
                request.openOnly = true
                request.keepReady = true
                request.followCues = true
                request.maxSteps = min(settings.maxSteps, steps)
                request.maxRetries = 0
                request.maxTokens = min(25_600, settings.maxTokens)
                if live {
                    // $0.0048 plus $0.0052 for one final in-flight request.
                    let cap = min(0.0048, settings.maxCostUsd ?? 0.0048)
                    try request.applyCostLimit(cap)
                    guard let bound = request.maxCostUsd, bound <= cap else { throw Failure.settings }
                    try consent?.revalidate(for: origin)
                    OrbitOpenAICheck.usage.begin()
                }
                let id = try await client.create(request)
                let deadline = ContinuousClock.now.advanced(by: .seconds(85))
                var result: Agent?
                while ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(180))
                    try consent?.revalidate(for: origin)
                    let state = try await client.snapshot()
                    guard state.tasks.count == 1, !state.stopped, state.bindings.isEmpty,
                        !state.browserConnected,
                        let task = state.tasks.first, task.id == id, task.mode == .autonomous,
                        task.provider == (live ? "openai" : "mock"), task.confirmation == nil,
                        task.target == "web", task.cueWorkspace == true
                    else { throw Failure.target }
                    if live { OrbitOpenAICheck.usage.sample(task) }
                    if task.state.isTerminal || task.state == .paused
                        || (task.state == .waitingForUser && task.followingCues != true)
                    {
                        result = task
                        break
                    }
                }
                guard let task = result else { throw Failure.timeout }
                if !live {
                    print(
                        "Rehearsal state=\(task.state.rawValue) ready=\(task.awaitingInstruction == true) rows=\(task.history.count) note=\(task.summary)"
                    )
                }
                let usage = live ? try OrbitOpenAICheck.usage.settle(task) : nil
                let journal = try await client.call("journal", Empty(), as: GeneralJournal.self)
                let actions = try journal.verified(task)
                let page = try InteractionPage(task, origin: origin)
                let words = page.rows.compactMap {
                    $0["text"]?.string?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                }
                var points = 0
                for (number, label) in zip(words, words.dropFirst())
                where label == "point" || label == "points" {
                    points = Int(number) ?? 0
                }
                let count = actions.filter { $0 == .press }.count
                let verified =
                    task.awaitingInstruction == true && task.state == .waitingForUser
                    && count >= 4 && count <= steps && actions.count == count + 1
                    && actions.first == .read
                    && journal.entries.count == 2 * actions.count && points > 0
                    && task.metrics["direct_arrows"]?.double == Double(count)
                    && task.metrics["combined_model_calls"]?.double == (live ? 1 : 0)
                    && (!live
                        || (usage?.calls == 1 && (usage?.cost ?? 40_001) <= 40_000
                            && task.metrics["direction_plans"]?.double == 1))
                await client.shutdown()
                let events = folder.appending(path: "events.jsonl")
                let proof = try Data(contentsOf: events).split(separator: 10)
                // Match against the engine's verified history. The order of
                // game keys alone cannot establish who proposed them.
                let presses = task.decisions?.filter { $0.verb == .press } ?? []
                let matched = presses.count == proof.count
                if matched {
                    var annotated = Data()
                    for (line, decision) in zip(proof, presses) {
                        guard
                            var fields = try JSONSerialization.jsonObject(with: Data(line))
                                as? [String: Any],
                            fields["verb"] as? String == "press"
                        else { throw Failure.evidence }
                        fields["source"] = decision.proposedBy.rawValue
                        annotated.append(try JSONSerialization.data(withJSONObject: fields))
                        annotated.append(10)
                    }
                    try annotated.write(to: events, options: .atomic)
                }
                let attributed =
                    matched && presses.first?.proposedBy == (live ? .model : .mock)
                    && presses.dropFirst().allSatisfy { $0.proposedBy == .cues }
                let passed =
                    verified && proof.count == count && attributed
                    && presses.allSatisfy { $0.outcome == .verified }
                let keys = [
                    "direction_start_detected", "direction_declined", "direction_start_changed",
                    "direction_plans",
                ]
                let counts = keys.map { "\($0)=\(Int(task.metrics[$0]?.double ?? 0))" }
                print("ORBIT_START " + counts.joined(separator: " "))
                print(
                    "ORBIT_DIRECTION live=\(live) verified=\(passed) keys=\(count) attempted=\(proof.count) points=\(points) calls=\(usage?.calls ?? 0) input=\(usage?.inputTokens ?? 0) output=\(usage?.outputTokens ?? 0) units=\(usage?.cost ?? 0)"
                )
                let decision: String
                if proof.isEmpty {
                    decision = "No direction was recorded."
                } else if !attributed {
                    decision = "The key attempts could not be matched to the expected decision sources."
                } else {
                    let opening =
                        live
                        ? "Luna proposed the first key from four permitted directions."
                        : "The mock supplied the fixed opening key."
                    decision =
                        opening
                        + (proof.count > 1
                            ? " Local tracking supplied the other \(proof.count - 1)." : "")
                }
                let evidence = [
                    "kind": live ? "hybrid" : "tracking",
                    "decision": decision,
                    "limits":
                        "The test supplied the URL, disabled site recording, scrolled to the game and blocked uploads. "
                        + (live
                            ? "Only the opening direction could use a planner." : "No planner was used.")
                        + " Individual hits were not graded.",
                    "result": passed
                        ? "Orbit verified \(count) key presses. The final visible score was \(points)."
                        : "The run did not pass all input and score checks.",
                ]
                let info: [String: Any] = [
                    "title": "Private direction exercise", "site": "acelisweaven.github.io",
                    "model": live ? "GPT-6 Luna · start only" : "Offline mock",
                    "goal": live
                        ? "Play Arrow Hero" : "Rehearse direction tracking on the practice page.",
                    "ended": Date().timeIntervalSince1970, "passed": passed,
                    "autonomousDirections": true,
                    "evidence": evidence,
                ]
                try JSONSerialization.data(withJSONObject: info).write(
                    to: folder.appending(path: "take.json"))
                try fm.moveItem(at: folder, to: camera.destination.appending(path: "directions"))
                guard passed else { throw Failure.evidence }
            } catch {
                await client.shutdown()
                throw error
            }
        }
    }
#endif
