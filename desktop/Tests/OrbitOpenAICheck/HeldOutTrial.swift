#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    import Foundation
    import InteractionSupport
    import OrbitCore
    import OrbitIPC

    /// One opt-in run. Never accept a caller-supplied URL, seed, provider,
    /// goal or action. Every workspace gets a fresh isolated browser context.
    @MainActor final class HeldOutTrial {
        typealias Failure = OrbitOpenAICheck.Failure
        static let paid = "--approve-one-held-out-luna-usd-0.054"
        static let offline = "--check-held-out-guard"
        private let fixture = HeldOutFixture()
        private let engine = EngineClient { _ in }
        private var ended = Set<String>()
        private var started = 0
        private var charged = 0
        private var verified = 0

        private func trace(_ message: String) {
            FileHandle.standardError.write(Data(("ORBIT_HELD " + message + "\n").utf8))
        }

        func run() async throws {
            defer {
                trace(
                    "started=\(started) ended=\(ended.count) verified=\(verified)/3 "
                        + "cap_usd=0.054 desktop_focus=untested"
                )
            }
            do {
                guard started == 0, ended.isEmpty else { throw Failure.arguments }
                try HeldOutBudget.validateRates()
                let (config, catalog) = try await fixture.launch()
                let origin = catalog.origin
                let consent = try LunaConsent.load(.browser([origin]))
                // LunaConsent validates the stored OpenAI profile. approvedProfile
                // creates a separate Luna profile for this invocation alone.
                trace("manifest=\(HeldOutFixture.pin) seed=\(fixture.seed) stage=credential")
                // Only the loopback fixture is idle at this point. No page,
                // grant deadline or billable request exists during Keychain UI.
                let configured = try await OrbitOpenAICheck.approvedProfile(
                    for: origin, consent: consent)
                let provider = try Self.trialProvider(configured)
                try check(origin, consent)
                let initial = try await engine.start(config)
                guard initial.tasks.isEmpty, initial.bindings.isEmpty,
                    !initial.browserConnected, !initial.stopped
                else { throw Failure.target }
                var trials: [HeldOutAttempt] = []
                for entry in catalog.tasks {
                    trials.append(try await evaluate(entry, origin, consent, provider))
                }
                await engine.shutdown()
                try await fixture.stop()
                guard trials.count == 3, ended.count == 3 else { throw Failure.evidence }
                // The score files are inaccessible to the planner. Do not
                // inspect them until every trial and the server have stopped.
                for (index, trial) in trials.enumerated() {
                    let score = try fixture.score(catalog.tasks[index].id)
                    let passed = score.accepts(trial)
                    if passed { verified += 1 }
                    let first = score.firstCorrect.map(String.init) ?? "none"
                    let last = score.finalCorrect.map(String.init) ?? "none"
                    trace(
                        "trial=\(index + 1) passed=\(passed) visited=\(score.visited) "
                            + "writes=\(score.writes) clicks=\(score.clicks) duplicates=\(score.duplicates) "
                            + "first_correct=\(first) final_correct=\(last) "
                            + "rejected=\(score.rejected) interference=\(score.interference)"
                    )
                }
                guard verified == 3 else { throw Failure.evidence }
            } catch {
                if engine.available { try? await engine.control(.stop) }
                await engine.shutdown()
                await fixture.cleanup()
                throw error
            }
            await fixture.cleanup()
        }

        private func check(_ origin: String, _ consent: LunaConsent) throws {
            try Task.checkCancellation()
            guard fixture.process.isRunning else { throw Failure.target }
            try consent.revalidate(for: origin)
        }

        /// The priced, official OpenAI adapter selects the default service
        /// tier and store=false. It defines neither tools nor cache retention.
        /// Refuse any supplied overrides and add only the reasoning effort.
        static func trialProvider(_ configured: Provider) throws -> Provider {
            var provider = configured
            let endpoint = "https://api.openai.com/v1"
            guard provider.kind == .openai, provider.model == OrbitOpenAICheck.luna,
                provider.structured, provider.stream, !provider.vision, provider.allowRemote,
                provider.options == nil, (provider.endpoint ?? endpoint) == endpoint,
                provider.inputUsdPerMillion == OrbitOpenAICheck.lunaInput,
                provider.outputUsdPerMillion == OrbitOpenAICheck.lunaOutput
            else { throw Failure.settings }
            provider.maxRequestBytes = HeldOutBudget.bodyBytes
            var options = VendorOptionsPayload(kind: .openai)
            options.effort = "medium"
            provider.options = options
            return provider
        }

        static func request(
            _ entry: InteractionEntry, _ origin: String, _ settings: Preferences, _ provider: Provider
        ) throws -> Start {
            var policy = Policy(categories: settings.categories.union(Preferences().categories).sorted())
            policy.allowedOrigins = [origin]
            policy.allowedTargets = ["web"]
            policy.excludedTargets = settings.excludedApps.sorted().map { "native:" + $0 }
            var request = Start(
                goal: entry.goal, mode: .autonomous, target: "web", url: entry.url, headless: true,
                provider: provider, policy: policy, readOnly: false,
                ttlSeconds: min(300, settings.ttlMinutes * 60))
            request.keepReady = true
            request.maxSteps = min(HeldOutBudget.maxSteps, settings.maxSteps)
            request.maxRetries = 0
            request.maxTokens = min(95_000, settings.maxTokens)
            let limit = try HeldOutBudget.limit(settings.maxCostUsd)
            try request.applyCostLimit(limit)
            guard request.maxCostUsd == limit, request.decision == nil, request.verifyText == nil,
                !request.finishOnMatch, !request.allowWwwRedirect, !request.allowVisualInput,
                !request.plannerScroll, request.directScroll == nil, !request.followCues,
                !request.policy.shareImage, request.provider.maxRequestBytes == HeldOutBudget.bodyBytes
            else { throw Failure.settings }
            return request
        }

        private func evaluate(
            _ entry: InteractionEntry, _ origin: String, _ consent: LunaConsent, _ provider: Provider
        ) async throws -> HeldOutAttempt {
            try check(origin, consent)
            guard started == ended.count, started < 3,
                charged + HeldOutBudget.taskUnits <= HeldOutBudget.totalUnits
            else { throw Failure.evidence }
            let request = try Self.request(entry, origin, consent.settings, provider)
            let began = ContinuousClock.now
            started += 1
            trace("trial=\(started) stage=create")
            OrbitOpenAICheck.usage.begin()
            let id = try await engine.create(request)
            guard !ended.contains(id) else { throw Failure.target }
            var inputs = HeldOutInputs()
            var lastNonce: String?
            let deadline = ContinuousClock.now.advanced(by: .seconds(300))
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
                let state = try await engine.snapshot()
                guard !state.stopped, !state.browserConnected, state.bindings.isEmpty,
                    state.tasks.count == started,
                    Set(state.tasks.map(\.id)) == ended.union([id]),
                    state.tasks.allSatisfy({ $0.id == id || $0.state.isTerminal }),
                    let task = state.tasks.first(where: { $0.id == id }),
                    task.mode == .autonomous, task.target == "web", task.provider == "openai",
                    task.goal == entry.goal, task.routineNavigation == nil,
                    task.plannerScroll != true, task.followingCues != true
                else { throw Failure.target }
                OrbitOpenAICheck.usage.sample(task)
                try check(origin, consent)
                if let preview = task.preview {
                    guard preview["origin"]?.string == origin, preview["image"] == nil,
                        preview["source"]?.string == "playwright"
                    else { throw Failure.target }
                }
                guard task.state.isTerminal || task.state == .paused || task.state == .waitingForUser
                else { continue }
                if let prompt = task.confirmation, prompt.nonce == lastNonce { continue }
                let usage = try OrbitOpenAICheck.usage.settle(task)
                guard HeldOutBudget.accepts(usage) else { throw Failure.evidence }
                if let prompt = task.confirmation {
                    guard task.state == .waitingForUser else { throw Failure.approval }
                    let view = try InteractionPage(task, origin: origin)
                    if inputs.admit(
                        prompt, page: view, entry: entry, origin: origin, modelCalls: usage.calls,
                        now: Date().timeIntervalSince1970)
                    {
                        try check(origin, consent)
                        lastNonce = prompt.nonce
                        OrbitOpenAICheck.usage.begin()
                        try await engine.approve(
                            id: id, nonce: prompt.nonce, allow: true, routineNavigation: false)
                        continue
                    }
                    trace("trial=\(started) approval=withheld")
                }
                charged += usage.cost
                trace("trial=\(started) duration=\(began.duration(to: .now))")
                return try await conclude(task, inputs, origin, usage)
            }
            throw Failure.timeout
        }

        private func conclude(
            _ task: Agent, _ inputs: HeldOutInputs, _ origin: String, _ usage: GeneralUsage
        ) async throws -> HeldOutAttempt {
            let journal = try await engine.call("journal", Empty(), as: GeneralJournal.self)
            let rows = journal.entries.filter { $0.taskId == task.id }
            let receipts = (try? GeneralJournal(entries: rows).verified(task)) ?? []
            let ready =
                task.state == .waitingForUser && task.awaitingInstruction == true
                && task.confirmation == nil && task.requiresRestart != true
            if !task.state.isTerminal {
                try await engine.control(ready ? .finishWorkspace : .cancel, id: task.id)
            }
            let final = try await engine.snapshot()
            guard let last = final.tasks.first(where: { $0.id == task.id }), last.state.isTerminal,
                !final.stopped, !final.browserConnected, final.bindings.isEmpty,
                final.tasks.count == started, final.tasks.allSatisfy({ $0.state.isTerminal }),
                try GeneralUsage(last.metrics, luna: true).cost == usage.cost
            else { throw Failure.evidence }
            let page = try? InteractionPage(task, origin: origin)
            let completed =
                ready && last.state == .completed && page.map(inputs.unchanged) == true
                && rows.count == receipts.count * 2 && task.history.count == receipts.count
            let trial = HeldOutAttempt(
                completed: completed, approved: inputs.count, receipts: receipts,
                decisions: task.decisions ?? [], calls: usage.calls)
            ended.insert(task.id)
            trace(
                "trial=\(started) completed=\(completed) provenance=\(trial.hasProvenance) "
                    + "approvals=\(inputs.count) reads=\(receipts.filter { $0 == .read }.count) "
                    + "extracts=\(receipts.filter { $0 == .extract }.count) "
                    + "calls=\(usage.calls) in=\(usage.inputTokens) out=\(usage.outputTokens) "
                    + "known_quarter_micro_usd=\(usage.cost)"
            )
            return trial
        }
    }
#endif
