import Foundation
import InteractionSupport
import OrbitAccessibility
import OrbitCore
import OrbitIPC

/// One explicit developer check against the inactive synthetic AppKit app.
/// The only native adapter is a private pipe to that child process.
@MainActor final class NativeTrial {
    typealias Failure = OrbitOpenAICheck.Failure
    static let paid = "--approve-one-native-luna-session-usd-0.01"
    static let preflight = "--check-native-session"
    // Quarter-microdollars, with room for one final billable response.
    // 16,384 request bytes + 8,192 overhead and 4,096 output tokens
    // (including reasoning) cost up to 20,480 units at the checked rates.
    private static let limit = 40_000
    private static let reserve = 21_000
    private static let requestBytes = 16_384
    private static let writes: [Action.Verb] = [.type, .click]

    private let live: Bool
    private let fixture = FixtureChannel()
    private let term =
        (["Linden", "Birch", "Coral", "Fir"].randomElement() ?? "Fir")
        + String(Int.random(in: 1000...9999))
    private lazy var engine = EngineClient { [weak self] event in
        if case .native(let request) = event {
            Task { await self?.handle(request) }
        }
    }
    private var settings = Preferences()
    private var consent: LunaConsent?

    private func check(starting: Bool = false) throws {
        guard live else { return }
        guard let consent else { throw Failure.settings }
        try consent.revalidate(for: FixtureChannel.target)
        if starting { OrbitOpenAICheck.usage.begin() }
    }
    private var gate: NativeGate?
    private var pending: FixtureChannel.Permit?
    private var activeID: String?
    private var closed = false
    private var denied = false
    private var completed = Set<String>()
    private var nonces = Set<String>()
    private var observations = Set<String>()
    private var writes: [Action.Verb] = []
    private var last: GeneralUsage?
    private enum Stage: String {
        case fixture, engine, provider, scope, create, snapshot, journal, usage, budget, witness,
            preview, completion, shutdown, approval, dispatch, final
    }
    private var stage = Stage.fixture

    init(live: Bool) { self.live = live }

    private func trace(_ message: String) {
        FileHandle.standardError.write(Data(("ORBIT_NATIVE " + message + "\n").utf8))
    }

    func run() async throws {
        let root = URL(filePath: "/private/tmp/orbit-native-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let config = EngineConfiguration.local(testDirectory: root)
        try await fixture.start(root: config.projectRoot, temporary: root)
        do {
            let first = try await checkedView()
            stage = .engine
            let state = try await engine.start(config)
            guard state.tasks.isEmpty, state.bindings.isEmpty, !state.stopped,
                !state.browserConnected
            else { throw Failure.target }
            if live {
                stage = .provider
                let provider = try await approvedProvider()
                try await perform(
                    "Type \(term) into Search, then click Run search.", provider: provider,
                    steps: Self.writes)
            } else {
                // The offline provider understands one command at a time.
                // Rehearse both real approvals with no profile or model access.
                try await perform("Type \(term) into Search.", provider: Provider(), steps: [.type])
                try await perform("Click Run search.", provider: Provider(), steps: [.click])
            }
            stage = .final
            let final = try await checkedView()
            guard writes == Self.writes, nonces.count == 2, pending == nil, !denied,
                final.fingerprint != first.fingerprint,
                final["fixture-search"] == term, final["fixture-result"] == "Results for \(term)"
            else { throw Failure.evidence }
        } catch {
            trace(
                "stopped stage=\(stage.rawValue) live=\(live) approvals=\(nonces.count) writes=\(writes.count) accepted_units=\(last?.cost ?? 0)"
            )
            gate?.cancel(revoke: true)
            try? await engine.control(.stop)
            await engine.shutdown()
            _ = await fixture.stop()
            throw error
        }
        await engine.shutdown()
        guard await fixture.stop() else { throw Failure.target }
        let usd = Double(last?.cost ?? 0) / Double(GeneralBudget.units)
        trace(
            "passed=true live=\(live) inactive=true writes=2 calls=\(last?.calls ?? 0) estimated_usd=\(usd)"
        )
    }

    private func approvedProvider() async throws -> Provider {
        let endpoint = "https://api.openai.com/v1"
        guard live else { throw Failure.settings }
        let grant = try LunaConsent.load(.nativeFixture)
        consent = grant
        settings = grant.settings
        var provider = try await OrbitOpenAICheck.approvedProfile(
            for: FixtureChannel.target, consent: grant)
        guard provider.kind == .openai, provider.model == OrbitOpenAICheck.luna,
            provider.stream, provider.structured, !provider.vision, provider.allowRemote,
            provider.options == nil, (provider.endpoint ?? endpoint) == endpoint,
            provider.inputUsdPerMillion == OrbitOpenAICheck.lunaInput,
            provider.outputUsdPerMillion == OrbitOpenAICheck.lunaOutput
        else { throw Failure.settings }
        provider.maxRequestBytes = Self.requestBytes
        var options = VendorOptionsPayload(kind: .openai)
        options.effort = "medium"
        provider.options = options
        return provider
    }

    private func perform(_ goal: String, provider: Provider, steps: [Action.Verb]) async throws {
        stage = .scope
        let start = writes.count
        var policy = Policy(categories: settings.categories.union(Preferences().categories).sorted())
        policy.allowedTargets = [FixtureChannel.target]
        policy.excludedTargets = settings.excludedApps.sorted().map { "native:" + $0 }
        let ttl = min(settings.ttlMinutes * 60, 120)
        var request = Start(
            goal: goal, mode: .background, target: FixtureChannel.target,
            provider: provider, policy: policy, ttlSeconds: ttl)
        request.maxSteps = min(6, settings.maxSteps)
        request.maxTokens = min(32_000, settings.maxTokens)
        request.maxRetries = 0
        if live {
            let usd = Double(Self.limit - Self.reserve) / Double(GeneralBudget.units)
            try request.applyCostLimit(min(usd, settings.maxCostUsd ?? usd))
            guard request.maxCostUsd != nil, completed.isEmpty, provider.kind == .openai
            else { throw Failure.settings }
        } else if provider.kind != .mock {
            throw Failure.settings
        }
        guard request.decision == nil, request.verifyText == nil, !request.finishOnMatch,
            !request.allowVisualInput, !request.policy.shareImage, !request.launchIfNeeded
        else { throw Failure.settings }
        closed = false
        let engine = self.engine
        let gate = NativeGate(
            mode: .background, readOnly: false, allowVisual: false, ttl: ttl,
            connected: { engine.available })
        self.gate = gate
        stage = .create
        try check(starting: true)
        let id = try await engine.create(request)
        activeID = id
        let deadline = ContinuousClock.now.advanced(by: .seconds(ttl))
        while ContinuousClock.now < deadline {
            stage = .snapshot
            try await Task.sleep(for: .milliseconds(80))
            let state = try await engine.snapshot()
            guard !denied, state.bindings.isEmpty, !state.browserConnected, !state.stopped,
                Set(state.tasks.map(\.id)) == completed.union([id]),
                state.tasks.allSatisfy({ $0.id == id || $0.state == .completed }),
                let task = state.tasks.first(where: { $0.id == id }), task.goal == goal,
                task.mode == .background, task.target == FixtureChannel.target,
                task.provider == (live ? "openai" : "mock")
            else { throw Failure.target }
            if live { OrbitOpenAICheck.usage.sample(task) }
            try check()
            let ended =
                task.state.isTerminal || task.state == .paused
                || (task.state == .waitingForUser && task.confirmation == nil)
            guard ended || task.confirmation != nil else { continue }
            if let prompt = task.confirmation, nonces.contains(prompt.nonce) { continue }
            trace(GeneralUsage.diagnostics(task))
            stage = .journal
            let journal = try await engine.call("journal", Empty(), as: GeneralJournal.self)
            let entries = journal.entries.filter { $0.taskId == id }
            if entries.count != task.history.count * 2 {
                trace("journal_rows=\(entries.count) history_count=\(task.history.count)")
            }
            let receipts = try GeneralJournal(entries: entries).verified(task)
            guard entries.count == receipts.count * 2, task.history.count == receipts.count,
                receipts.filter(\.mutates) == Array(writes.dropFirst(start))
            else { throw Failure.evidence }
            stage = .usage
            try account(task, receipts: receipts.count)
            stage = .witness
            let actual = try await checkedView()
            stage = .preview
            let observation = try checkPreview(task, actual)
            if ended {
                stage = .completion
                guard task.state == .completed, task.confirmation == nil, pending == nil,
                    Array(writes.dropFirst(start)) == steps
                else { throw Failure.evidence }
                stage = .shutdown
                for _ in 0..<100 where !closed { try await Task.sleep(for: .milliseconds(20)) }
                guard closed, !gate.active, !denied else { throw Failure.target }
                completed.insert(id)
                activeID = nil
                return
            }
            stage = .approval
            guard task.state == .waitingForUser, let review = task.confirmation, gate.active,
                pending == nil, writes.count - start < steps.count,
                let permit = FixtureChannel.Permit(
                    review: review, observation: observation, fingerprint: actual.fingerprint,
                    term: term, expected: steps[writes.count - start]),
                nonces.insert(review.nonce).inserted
            else { throw Failure.approval }
            if live { try TrialAttribution.requirePlanner(review.proposedBy) }
            pending = permit
            try check(starting: true)
            gate.permitOneAction(review)
            stage = .dispatch
            try await engine.approve(id: id, nonce: review.nonce, allow: true)
        }
        throw Failure.timeout
    }
}

extension NativeTrial {
    private func account(_ task: Agent, receipts: Int) throws {
        guard task.metrics["screenshots_transmitted"]?.double == 0,
            task.metrics["retries"]?.double == 0
        else { throw Failure.evidence }
        if !live {
            guard task.metrics["combined_model_calls"]?.double == 0,
                task.metrics["combined_tokens"]?.double == 0
            else { throw Failure.evidence }
            return
        }
        let usage = try OrbitOpenAICheck.usage.settle(task)
        stage = .budget
        let turns = usage.calls - (last?.calls ?? 0)
        let inputs = usage.inputTokens - (last?.inputTokens ?? 0)
        let outputs = usage.outputTokens - (last?.outputTokens ?? 0)
        guard turns > 0, usage.calls == receipts + 1, inputs >= turns, outputs >= turns,
            inputs <= turns * (Self.requestBytes + 8_192), outputs <= turns * 4_096,
            usage.cost <= Self.limit, task.metrics["local_completions"]?.double ?? 0 == 0,
            task.metrics["instruction_stops"]?.double ?? 0 == 0,
            task.confirmation == nil || usage.cost < Self.limit - Self.reserve
        else { throw Failure.evidence }
        last = usage
    }

    private func checkPreview(_ task: Agent, _ actual: FixtureChannel.View) throws -> String {
        guard let view = task.preview, view["source"]?.string == "application",
            view["generation"]?.double == 1, view["origin"]?.string == "",
            view["image"] == nil, let observation = view["observation_id"]?.string,
            observations.insert(observation).inserted,
            case .array(let rows) = view["elements"], rows.count == actual.elements.count,
            zip(rows, actual.elements).allSatisfy({ row, control in
                row["id"]?.string == control.id && row["role"]?.string == control.role
                    && row["text"]?.string == control.text
            })
        else { throw Failure.evidence }
        return observation
    }

    /// No content from the app, even from this fixture, can be relayed
    /// unless it exactly matches the permitted state at this point.
    private func checkedView(after action: Action? = nil, fingerprint: String? = nil)
        async throws -> FixtureChannel.View
    {
        let count = writes.count + (action == nil ? 0 : 1)
        let view = try await fixture.view(after: action, fingerprint: fingerprint)
        guard count <= 2, view["fixture-search"] == (count > 0 ? term : "Search"),
            view["fixture-result"] == (count == 2 ? "Results for \(term)" : "Ready"),
            view.fingerprint != fingerprint
        else { throw Failure.evidence }
        return view
    }

    private func handle(_ request: NativeRequest) async {
        do {
            for _ in 0..<30 where activeID == nil { try await Task.sleep(for: .milliseconds(5)) }
            guard let gate, !denied, !closed, request.taskId == activeID,
                request.mode == .background, request.target == FixtureChannel.target,
                request.shareImage != true, request.image == nil, request.localInput == nil,
                request.width == nil, request.height == nil
            else { throw Failure.target }
            if request.operation != .close { try check() }
            switch request.operation {
            case .observe:
                let epoch = try gate.begin()
                let view = try await checkedView()
                try gate.check(epoch)
                try check()
                try await engine.nativeResult(request, view)
            case .execute:
                guard let permit = pending, permit.accepts(request), let action = request.action,
                    let fingerprint = request.fingerprint, writes.count < Self.writes.count,
                    action.action == Self.writes[writes.count]
                else { throw Failure.approval }
                pending = nil
                let epoch = try gate.begin(action.action, nonce: request.approvalNonce)
                try gate.check(epoch)
                _ = try await checkedView(after: action, fingerprint: fingerprint)
                try gate.check(epoch)
                writes.append(action.action)
                try await engine.nativeResult(request, Receipt(.verified, "AppKit fixture state"))
            case .close:
                gate.cancel(revoke: true)
                try await engine.nativeResult(request, Empty())
                closed = true
            case .infer, .ocr: throw Failure.target
            }
        } catch {
            trace("blocked_native operation=\(request.operation.rawValue) writes=\(writes.count)")
            denied = true
            gate?.cancel(revoke: true)
            try? await engine.nativeFailure(request, "Invalid fixture operation.")
        }
    }
}
