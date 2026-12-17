#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    import Foundation
    import InteractionSupport
    import OrbitAccessibility
    import OrbitCore
    import OrbitIPC

    /// A single live goal, no demonstration, prescribed verbs, model feedback or hints.
    /// The only permitted native target is this process's never-presented synthetic desk.
    @MainActor final class AppKitFree {
        typealias Failure = OrbitOpenAICheck.Failure
        // Units are quarter microdollars. Each reserve covers one entire
        // in-flight call, including 8,192 overhead and 4,096 output tokens.
        private let limit = 72_000  // $0.018
        private let requestBytes = 16_384
        private let reserve = 21_000  // Worst case 20,480 units.
        private let turns = 10
        private let metricPrefix = "ORBIT_APPKIT_FREE"

        private struct Permit {
            let nonce, observation, fingerprint, id: String
            let verb: Action.Verb
            let value: String?
            let source: DecisionSource?
            func accepts(_ input: NativeRequest) -> Bool {
                guard let action = input.action, action.action == verb,
                    action.observationId == observation, action.value == value,
                    action.target?.type == .element, action.target?.id == id,
                    action.target?.x == nil, action.target?.y == nil
                else { return false }
                return input.generation == 1 && input.approvalNonce == nonce
                    && input.fingerprint == fingerprint
            }
        }

        private enum Stage: String {
            case inspect, start, provider, create, observe, usage, journal, preview, approve, close,
                grade
        }
        private let live: Bool
        private let desk = AppKitFreeDesk()
        private var camera: AppKitFreeCamera?
        private let target = FixtureChannel.target
        private let consent: LunaConsent?
        private var policySettings = Preferences()
        private var stage = Stage.inspect
        private var gate: NativeGate?
        private var taskID: String?
        private var permitted: Permit?
        private var approvals = Set<String>()
        private var completed = Set<String>()
        private var observations = Set<String>()
        private var closed = false
        private var denied = false
        private var inconclusive = false
        private var usage: GeneralUsage?
        private lazy var engine = EngineClient { [weak self] event in
            if case .native(let request) = event {
                Task { await self?.handle(request) }
            }
        }

        init(consent: LunaConsent?) {
            self.consent = consent
            self.live = consent != nil
        }

        private func trace(_ metrics: String) {
            FileHandle.standardError.write(Data((metricPrefix + " " + metrics + "\n").utf8))
        }

        func run() async throws {
            guard taskID == nil, !closed else { throw Failure.target }
            if !live {
                try TrialAttribution.checkOffline()
                try AppKitFreeInventoryCheck.run()
            }
            let root = URL(filePath: "/private/tmp/orbit-inventory-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let start = ContinuousClock.now
            var passed = false
            defer {
                try? FileManager.default.removeItem(at: root)
                let elapsed = start.duration(to: .now).components
                let millis = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
                let units = usage?.cost ?? 0
                trace(
                    "passed=\(passed) live=\(live) stage=\(stage.rawValue) \(desk.grade) "
                        + "approvals=\(approvals.count) presses=\(desk.writes.filter { $0 == .click }.count) "
                        + "entries=\(desk.writes.filter { $0 == .type }.count) correct=\(desk.correct) "
                        + "known_calls=\(usage?.calls ?? 0) known_input=\(usage?.inputTokens ?? 0) "
                        + "known_output=\(usage?.outputTokens ?? 0) known_quarter_micro_usd=\(units) "
                        + "estimated_usd=\(Double(units) / Double(GeneralBudget.units)) elapsed_ms=\(millis)"
                )
            }
            let initial = try desk.inspect().view
            camera = try AppKitFreeCamera(root: root, fixture: desk, live: live)
            do {
                stage = .start
                let state = try await engine.start(.local(testDirectory: root))
                guard state.tasks.isEmpty, state.bindings.isEmpty, !state.browserConnected,
                    !state.stopped, desk.writes.isEmpty
                else { throw Failure.target }
                stage = .provider
                let provider = live ? try await approvedProvider() : Provider(kind: .mock)
                try camera?.begin()
                if live {
                    try await perform(provider, goal: desk.goal)
                } else if ProcessInfo.processInfo.environment["ORBIT_NATIVE_REPEAT_CHECK"] == "1" {
                    // Negative rehearsal only. This second explicit click is
                    // a no-op and must halt with one inconclusive receipt.
                    try await perform(provider, goal: "Click Save local draft.")
                    try await perform(provider, goal: "Click Save local draft.")
                    throw Failure.evidence
                } else {
                    // Only the deterministic mock needs an explicit command per task.
                    // Exercise mistakes and a wrong save before the shuffled happy path.
                    try await perform(provider, goal: "Type Wrong into Catalog code.")
                    try await perform(provider, goal: "Click Save local draft.")
                    guard !desk.correct, desk.saveCount == 1,
                        desk.firstSaveCorrect == false, desk.finalSaveCorrect == false
                    else { throw Failure.evidence }
                    try await perform(provider, goal: "Click Clear fields.")
                    for command in desk.rehearsal() {
                        try await perform(provider, goal: command)
                    }
                    guard desk.saveCount == 2, desk.firstSaveCorrect == false,
                        desk.finalSaveCorrect == true
                    else { throw Failure.evidence }
                }
                stage = .grade
                let final = try desk.inspect().view
                guard closed, !denied, gate?.active == false, permitted == nil,
                    approvals.count == desk.writes.count, !desk.writes.isEmpty,
                    final.fingerprint != initial.fingerprint, desk.correct
                else { throw Failure.evidence }
            } catch {
                gate?.cancel(revoke: true)
                try? await engine.control(.stop)
                await engine.shutdown()
                try? camera?.finish(passed: false)
                throw error
            }
            await engine.shutdown()
            try camera?.finish(passed: true)
            passed = true
        }

        private func approvedProvider() async throws -> Provider {
            guard let grant = consent,
                grant.settings.activeProfile.model == OrbitOpenAICheck.luna
            else { throw Failure.settings }
            try grant.revalidate(for: target)
            policySettings = grant.settings
            var provider = try await OrbitOpenAICheck.approvedProfile(for: target, consent: grant)
            let endpoint = "https://api.openai.com/v1"
            guard provider.kind == .openai, provider.model == OrbitOpenAICheck.luna,
                provider.allowRemote, provider.stream, provider.structured, !provider.vision,
                provider.options == nil, (provider.endpoint ?? endpoint) == endpoint,
                provider.inputUsdPerMillion == OrbitOpenAICheck.lunaInput,
                provider.outputUsdPerMillion == OrbitOpenAICheck.lunaOutput,
                OrbitOpenAICheck.lunaInput == 0.125, OrbitOpenAICheck.lunaOutput == 0.50
            else { throw Failure.settings }
            provider.maxRequestBytes = requestBytes
            var options = VendorOptionsPayload(kind: .openai)
            options.effort = "medium"
            provider.options = options
            return provider
        }

        private func check(starting: Bool = false) throws {
            try Task.checkCancellation()
            guard live else { return }
            guard let consent else { throw Failure.settings }
            try consent.revalidate(for: target)
            if starting { OrbitOpenAICheck.usage.begin() }
        }

        private func perform(_ provider: Provider, goal: String) async throws {
            stage = .create
            let start = desk.writes.count
            guard taskID == nil, !goal.isEmpty,
                !live || (start == 0 && completed.isEmpty)
            else { throw Failure.target }
            closed = false
            let settings = policySettings
            var policy = Policy(categories: settings.categories.union(Preferences().categories).sorted())
            policy.allowedTargets = [target]
            policy.excludedTargets = settings.excludedApps.sorted().map { "native:" + $0 }
            let ttl = min(settings.ttlMinutes * 60, 120)
            var request = Start(
                goal: goal, mode: .background, target: target, provider: provider, policy: policy,
                ttlSeconds: ttl)
            request.maxSteps = min(turns, settings.maxSteps)
            request.maxTokens = min(48_000, settings.maxTokens)
            request.maxRetries = 0
            if live {
                let ceiling = Double(limit - reserve) / Double(GeneralBudget.units)
                try request.applyCostLimit(min(ceiling, settings.maxCostUsd ?? ceiling))
                guard let bound = request.maxCostUsd, bound <= ceiling, provider.kind == .openai
                else { throw Failure.settings }
            } else if provider.kind != .mock {
                throw Failure.settings
            }
            guard !request.allowVisualInput, !request.policy.shareImage, !request.launchIfNeeded,
                request.decision == nil, request.verifyText == nil, !request.finishOnMatch
            else { throw Failure.settings }
            let engine = self.engine
            let gate = NativeGate(
                mode: .background, readOnly: false, allowVisual: false, ttl: ttl,
                connected: { engine.available })
            self.gate = gate
            try check(starting: true)
            let id = try await engine.create(request)
            taskID = id
            let deadline = ContinuousClock.now.advanced(by: .seconds(ttl))
            while ContinuousClock.now < deadline {
                stage = .observe
                try await Task.sleep(for: .milliseconds(70))
                let state = try await engine.snapshot()
                guard state.tasks.count == completed.count + 1,
                    Set(state.tasks.map(\.id)) == completed.union([id]),
                    state.tasks.allSatisfy({ $0.id == id || $0.state == .completed }),
                    let task = state.tasks.first(where: { $0.id == id }),
                    task.goal == goal, task.mode == .background, task.target == target,
                    task.provider == (live ? "openai" : "mock"), !state.stopped,
                    state.bindings.isEmpty, !state.browserConnected
                else {
                    let match = state.tasks.first(where: { $0.id == id })
                    trace(
                        "snapshot_tasks=\(state.tasks.count) expected=\(completed.count + 1) "
                            + "found=\(match != nil) goal_preserved=\(match?.goal == goal) "
                            + "state=\(match?.state.rawValue ?? "missing")")
                    throw Failure.target
                }
                if live { OrbitOpenAICheck.usage.sample(task) }
                try check()
                guard !denied else { throw Failure.approval }
                let ended =
                    task.state.isTerminal || task.state == .paused
                    || (task.state == .waitingForUser && task.confirmation == nil)
                guard ended || task.confirmation != nil else { continue }
                if !ended, let nonce = task.confirmation?.nonce, approvals.contains(nonce) { continue }
                trace(GeneralUsage.diagnostics(task))
                stage = .usage
                if inconclusive {
                    // No further inference is expected after an unverified
                    // write. Keep its charge and receipt distinct from a pass.
                    if live { usage = try OrbitOpenAICheck.usage.settle(task) }
                    stage = .journal
                    let journal = try await engine.call("journal", Empty(), as: GeneralJournal.self)
                    let matches = journal.entries.filter {
                        $0.taskId == id && $0.recovery == "RESULT"
                            && $0.verification == "INCONCLUSIVE"
                    }
                    trace("halt=inconclusive receipts=\(matches.count)")
                    throw Failure.evidence
                }
                try account(task)
                stage = .journal
                let journal = try await engine.call("journal", Empty(), as: GeneralJournal.self)
                let entries = journal.entries.filter { $0.taskId == id }
                let receipts = try GeneralJournal(entries: entries).verified(task)
                guard entries.count == receipts.count * 2, task.history.count == receipts.count,
                    receipts.allSatisfy({ [.type, .click, .read, .extract, .wait].contains($0) }),
                    receipts.filter(\.mutates) == Array(desk.writes.dropFirst(start))
                else { throw Failure.evidence }
                stage = .preview
                let actual = try desk.inspect()
                let observation = try preview(task, actual.view)
                if ended {
                    stage = .close
                    guard task.state == .completed, task.confirmation == nil, desk.writes.count > start,
                        approvals.count == desk.writes.count, permitted == nil
                    else { throw Failure.evidence }
                    for _ in 0..<100 where !closed { try await Task.sleep(for: .milliseconds(20)) }
                    guard closed, !gate.active, !denied else { throw Failure.target }
                    completed.insert(id)
                    taskID = nil
                    return
                }
                stage = .approve
                let index = desk.writes.count
                guard approvals.count == index, permitted == nil,
                    task.state == .waitingForUser, gate.active, let review = task.confirmation
                else { throw Failure.approval }
                if live { try TrialAttribution.requirePlanner(review.proposedBy) }
                let verb = review.verb
                let value = try proposedText(review)
                let control = try actual.reviewed(review, verb: verb, value: value)
                let role = try desk.role(control)
                trace(
                    "proposal=\(index + 1) verb=\(verb.rawValue) control=\(role) "
                        + "value_length=\(value?.utf8.count ?? 0)")
                permitted = Permit(
                    nonce: review.nonce, observation: observation,
                    fingerprint: actual.view.fingerprint, id: control, verb: verb, value: value,
                    source: review.proposedBy)
                guard approvals.insert(review.nonce).inserted else { throw Failure.approval }
                try check(starting: true)
                gate.permitOneAction(review)
                try await engine.approve(id: id, nonce: review.nonce, allow: true)
            }
            throw Failure.timeout
        }

        /// Only bounded, non-executable ASCII labels are appropriate in this
        /// private test. Validate the *entire* review against the cell afterward.
        /// Do not compare the proposal with the desk's expected answer.
        private func proposedText(_ review: Confirmation) throws -> String? {
            if review.verb == .click { return nil }
            guard review.verb == .type,
                let draft = review.description.prefixMatch(
                    of: #/Type “([A-Za-z0-9][A-Za-z0-9 -]{0,31})” → /#)
            else { throw Failure.approval }
            return String(draft.1)
        }

        private func account(_ task: Agent) throws {
            guard task.metrics["screenshots_transmitted"]?.double == 0,
                task.metrics["retries"]?.double == 0
            else { throw Failure.evidence }
            if !live {
                guard task.metrics["combined_model_calls"]?.double == 0,
                    task.metrics["combined_tokens"]?.double == 0
                else { throw Failure.evidence }
                return
            }
            let total = try OrbitOpenAICheck.usage.settle(task)
            let calls = total.calls - (usage?.calls ?? 0)
            let inputs = total.inputTokens - (usage?.inputTokens ?? 0)
            let outputs = total.outputTokens - (usage?.outputTokens ?? 0)
            usage = total
            guard calls > 0, total.calls <= turns, total.calls == task.history.count + 1,
                (calls...calls * (requestBytes + 8192)).contains(inputs),
                (calls...calls * 4096).contains(outputs), total.cost <= limit,
                task.metrics["local_completions"]?.double ?? 0 == 0,
                task.metrics["instruction_stops"]?.double ?? 0 == 0,
                task.confirmation == nil
                    || (total.cost < limit - reserve && total.calls < turns)
            else { throw Failure.evidence }
        }

        private func preview(_ task: Agent, _ actual: RawView) throws -> String {
            guard let view = task.preview, view["source"]?.string == "application",
                view["generation"]?.double == 1, view["origin"]?.string == "", view["image"] == nil,
                let id = view["observation_id"]?.string, id.wholeMatch(of: /[0-9a-f]{32}/) != nil,
                observations.insert(id).inserted,
                case .array(let rows) = view["elements"], rows.count == actual.elements.count,
                zip(rows, actual.elements).allSatisfy({ row, control in
                    row["id"]?.string == control.id && row["role"]?.string == control.role
                        && row["text"]?.string == control.text
                })
            else { throw Failure.evidence }
            return id
        }

        private func handle(_ input: NativeRequest) async {
            do {
                for _ in 0..<30 where taskID == nil { try await Task.sleep(for: .milliseconds(5)) }
                guard let gate, !closed, !denied, input.taskId == taskID,
                    input.mode == .background, input.target == target, input.localInput == nil,
                    input.shareImage != true, input.image == nil, input.width == nil, input.height == nil
                else { throw Failure.target }
                if input.operation != .close { try check() }
                switch input.operation {
                case .observe:
                    let epoch = try gate.begin()
                    let view = try desk.inspect().view
                    try gate.check(epoch)
                    try check()
                    try await engine.nativeResult(input, view)
                case .execute:
                    guard !inconclusive, let permit = permitted, permit.accepts(input),
                        let action = input.action,
                        desk.writes.count + 1 == approvals.count
                    else { throw Failure.approval }
                    permitted = nil
                    let epoch = try gate.begin(permit.verb, nonce: input.approvalNonce)
                    let frame = try desk.inspect()
                    guard frame.view.fingerprint == permit.fingerprint else { throw Failure.approval }
                    let dispatched = camera?.timestamp
                    let receipt = try desk.dispatch(action, frame: frame, gate: gate, epoch: epoch)
                    inconclusive = receipt.verified != .verified
                    try gate.check(epoch)
                    if let dispatched {
                        try camera?.record(frame, action: action, at: dispatched, source: permit.source)
                        try gate.check(epoch)
                    }
                    try await engine.nativeResult(input, receipt)
                case .close:
                    gate.cancel(revoke: true)
                    try await engine.nativeResult(input, Empty())
                    closed = true
                case .infer, .ocr: throw Failure.target
                }
            } catch {
                denied = true
                gate?.cancel(revoke: true)
                try? await engine.nativeFailure(input, "Invalid private control request.")
            }
        }
    }

#endif
