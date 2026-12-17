import Foundation
import InteractionSupport
import OrbitCore
import OrbitIPC

/// A single child engine, isolated Chromium workspaces and at most one
/// billable turn at a time. The server's answer files are read only at the end.
@MainActor final class InteractionTrial {
    typealias Failure = OrbitOpenAICheck.Failure
    static let preflight = "--check-interaction-pages"
    static let recorded = "--record-one-luna-interaction-session-usd-0.04"
    static let publicVideo = "--record-one-luna-public-session-usd-0.04"
    static let cameraCheck = "--check-interaction-recording"
    static let paid = "--approve-one-luna-interaction-session-usd-0.04"
    // Quarters of a microdollar. Reserve one entire in-flight response
    // (49,152 UTF-8 request bytes + 8,192 overhead + 4,096 output tokens).
    private var limit: Int {
        if let standalone {
            // The independently scored list has $0.021 including the
            // unreported-response reserve, even when run by itself.
            return standalone.contains(where: { $0.listOutcome != nil }) ? 84_000 : 96_000
        }
        return fresh ? 120_000 : 160_000
    }
    static let reserve = 40_000
    var charged = 0
    var calls = 0
    let live: Bool
    let fresh: Bool
    let client = EngineClient { _ in }
    let root = URL(filePath: "/private/tmp/orbit-x-\(UUID().uuidString)")
    let fixtures: [InteractionFixture]
    var settings = Preferences()
    private var consent: LunaConsent?
    var done = Set<String>()
    let started = ContinuousClock.now

    private let video: Bool
    private let publicOnly: Bool
    private let standalone: [InteractionSite]?
    private var camera: TrialCamera?

    init(
        live: Bool, fresh: Bool = false, video: Bool = false, publicOnly: Bool = false,
        standalone: [InteractionSite]? = nil, consent: LunaConsent? = nil
    ) {
        self.consent = consent
        self.standalone = standalone
        self.video = video
        self.publicOnly = publicOnly
        self.live = live
        self.fresh = fresh
        // Freeze just the previous suite's randomisation, never the answers.
        // URLs, document identities, handles and public text inputs stay fresh.
        if publicOnly || standalone != nil {
            fixtures = []
        } else if !fresh, let first = UUID(uuidString: "AACB5F72-F578-4D36-AF5B-0E9267873905"),
            let second = UUID(uuidString: "53616BA1-AEB1-4A11-AF91-6A030573A78D")
        {
            fixtures = [
                InteractionFixture(.session, seed: first), InteractionFixture(.play, seed: second),
            ]
        } else {
            fixtures = [InteractionFixture(.session), InteractionFixture(.play)]
        }
    }

    func trace(_ detail: String) {
        FileHandle.standardError.write(Data(("ORBIT_TRIAL " + detail + "\n").utf8))
    }

    private func check(_ site: InteractionSite, starting: Bool = false) throws {
        guard live else { return }
        guard let consent else { throw Failure.settings }
        try consent.revalidate(for: site.origin)
        if starting { OrbitOpenAICheck.usage.begin() }
    }
    func close() async {
        await client.shutdown()
        for fixture in fixtures { await fixture.close() }
        try? FileManager.default.removeItem(at: root)
    }

    func run() async throws {
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let config = EngineConfiguration.local(testDirectory: root)
            if video { camera = try TrialCamera(root: root, config: config, live: live) }
            var cases = [InteractionSite]()
            for fixture in fixtures {
                let catalog = try await fixture.open(config)
                trace("suite=\(fixture.kind.rawValue) seed=\(fixture.seed)")
                cases += catalog.tasks.map {
                    InteractionSite(entry: $0, origin: catalog.origin, fixture: fixture)
                }
            }
            if let standalone {
                guard !standalone.isEmpty, standalone.count <= 5, video, publicOnly,
                    standalone.allSatisfy({ $0.fixture == nil && $0.entry.url.hasPrefix("https://") })
                else { throw Failure.target }
                cases = standalone
            } else if !fresh {
                cases += InteractionSite.publicCases().filter { !publicOnly || !$0.entry.readOnly }
            }
            if video && standalone == nil {
                cases.append(InteractionSite.bookSearch())
                cases += InteractionSite.additionalPublicCases()
            }
            guard !cases.isEmpty else { throw Failure.target }
            for site in cases {
                guard try site.entry.routed() else { throw Failure.target }
            }
            var provider = Provider()
            if live {
                let grant: LunaConsent
                if standalone != nil {
                    // A suite already checked its original configuration before
                    // opening Keychain. A new profile must never renew that grant.
                    guard let consent, consent.settings.activeProfile.model == OrbitOpenAICheck.luna
                    else { throw Failure.settings }
                    grant = consent
                    for site in cases { try grant.revalidate(for: site.origin) }
                } else {
                    grant = try LunaConsent.load(.browser(Set(cases.map(\.origin))))
                }
                consent = grant
                settings = grant.settings
                trace("requesting_saved_credential")
                provider = try await OrbitOpenAICheck.approvedProfile(
                    for: cases[0].origin, consent: grant)
                guard provider.kind == .openai, provider.model == OrbitOpenAICheck.luna,
                    !provider.vision, provider.stream, provider.structured,
                    provider.allowRemote, provider.options == nil,
                    (provider.endpoint ?? "https://api.openai.com/v1") == "https://api.openai.com/v1",
                    provider.inputUsdPerMillion == OrbitOpenAICheck.lunaInput,
                    provider.outputUsdPerMillion == OrbitOpenAICheck.lunaOutput
                else { throw Failure.settings }
                provider.maxRequestBytes = 49_152
                do {
                    var tuning = VendorOptionsPayload(kind: .openai)
                    tuning.effort = "medium"
                    provider.options = tuning
                }
                trace("model=gpt-6-luna reasoning=medium fresh=\(fresh)")
            }
            let initial = try await client.start(camera?.engine ?? config)
            guard initial.tasks.isEmpty, !initial.browserConnected, initial.bindings.isEmpty,
                !initial.stopped
            else { throw Failure.target }
            var passed = 0
            for site in cases {
                trace("begin=\(site.name) elapsed=\(started.duration(to:.now))")
                do {
                    if try await evaluate(site, provider: provider) { passed += 1 }
                } catch {
                    trace("stopped=\(site.name) prior_cases=\(done.count) previous_units=\(charged)")
                    throw error
                }
            }
            trace(
                "live=\(live) passed=\(passed)/\(cases.count) calls=\(calls) usd=\(Double(charged)/Double(GeneralBudget.units)) elapsed=\(started.duration(to:.now))"
            )
            guard passed == cases.count else { throw Failure.evidence }
        } catch {
            try? await client.control(.stop)
            await close()
            throw error
        }
        await close()
    }

    func create(_ site: InteractionSite, provider: Provider) async throws -> String {
        let entry = site.entry
        var policy = Policy(
            categories: settings.categories.union(Preferences().categories).sorted(), shareImage: false)
        policy.allowedOrigins = [site.origin]
        policy.allowedTargets = ["web"]
        policy.excludedTargets = settings.excludedApps.sorted().map { "native:" + $0 }
        var request = Start(
            goal: live ? entry.goal : "Read the visible text", mode: .autonomous, target: "web",
            url: entry.url,
            headless: true, provider: provider, policy: policy, readOnly: !live || entry.readOnly,
            ttlSeconds: min(settings.ttlMinutes * 60, 420))
        request.keepReady = true
        request.maxRetries = 0
        request.maxSteps = min(10, settings.maxSteps)
        request.maxTokens = min(95_000, settings.maxTokens)
        if live {
            let available = limit - Self.reserve - charged
            guard available > 0 else { throw Failure.evidence }
            let usd = Double(available) / Double(GeneralBudget.units)
            try request.applyCostLimit(min(settings.maxCostUsd ?? usd, usd))
            guard request.maxCostUsd != nil else { throw Failure.settings }
        }
        guard request.decision == nil, request.verifyText == nil, !request.finishOnMatch,
            !request.allowWwwRedirect, !request.allowVisualInput, !request.plannerScroll
        else { throw Failure.settings }
        try check(site, starting: true)
        return try await client.create(request)
    }

    struct Record {
        var used = [InteractionPermit]()
        var approvals = [InteractionDispatch]()
        var nonces = Set<String>()
        var seen = Set<String>()
        var first, last: InteractionPage?
        var rejected = false
        var lastCalls = 0
    }

    func evidence(_ task: Agent) async throws -> [String]? {
        let journal = try await client.call("journal", Empty(), as: GeneralJournal.self)
        let entries = journal.entries.filter { $0.taskId == task.id }
        let verified = try GeneralJournal(entries: entries).verified(task)
        guard task.history.count == verified.count, entries.count == verified.count * 2,
            !verified.isEmpty
        else { return nil }
        return verified.map(\.rawValue)
    }

    func collect(_ id: String, site: InteractionSite, record: inout Record, follow: Bool = false)
        async throws -> Agent
    {
        let deadline = ContinuousClock.now.advanced(by: .seconds(200))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            let state = try await client.snapshot()
            guard !state.stopped, !state.browserConnected, state.bindings.isEmpty,
                Set(state.tasks.map(\.id)) == done.union([id]),
                state.tasks.allSatisfy({ $0.id == id || $0.state.isTerminal }),
                let task = state.tasks.first(where: { $0.id == id }),
                task.mode == .autonomous, task.target == "web",
                task.provider == (live ? "openai" : "mock"),
                site.fixture?.child.isRunning != false
            else {
                trace(
                    "scope_mismatch=\(site.name) stopped=\(state.stopped) bindings=\(state.bindings.count) tasks=\(state.tasks.count) expected=\(done.count+1) active=\(state.tasks.filter { !$0.state.isTerminal }.count)"
                )
                throw Failure.target
            }
            if live { OrbitOpenAICheck.usage.sample(task) }
            try check(site)
            if let view = task.preview {
                guard view["origin"]?.string == site.origin, view["image"] == nil,
                    view["source"]?.string == "playwright"
                else {
                    trace(
                        "preview_mismatch=\(site.name) state=\(task.state.rawValue) origin_ok=\(view["origin"]?.string == site.origin) source_ok=\(view["source"]?.string == "playwright") image=\(view["image"] != nil)"
                    )
                    throw Failure.target
                }
            }
            let ended =
                task.state.isTerminal || task.state == .paused
                || (task.state == .waitingForUser && task.confirmation == nil)
            guard ended || task.confirmation != nil else { continue }
            if let prompt = task.confirmation, record.nonces.contains(prompt.nonce) { continue }
            if live {
                trace(GeneralUsage.diagnostics(task))
                let usage = try OrbitOpenAICheck.usage.settle(task)
                trace(
                    "case=\(site.name) state=\(task.state.rawValue) inputs=\(record.used.count) receipts=\(task.history.count) calls=\(usage.calls) in=\(usage.inputTokens) out=\(usage.outputTokens) cumulative_units=\(charged+usage.cost)"
                )
                guard charged + usage.cost <= limit else { throw Failure.evidence }
            } else if task.metrics["combined_model_calls"]?.double != 0 {
                throw Failure.evidence
            }
            if ended {
                // Log fixed categories only. Task summaries and provider responses
                // may contain page or user text even after the privacy pass.
                let flags = [
                    "conflicts", "invalidations", "replans", "blocked_actions",
                    "unsupported_answers", "unverified_completions", "retries",
                ]
                .filter { (task.metrics[$0]?.double ?? 0) > 0 }
                let outcome: String
                switch task.summary {
                case "The planner proposed an invalid step. No step ran.": outcome = "invalid_step"
                case "Result unconfirmed. Check the target before taking further action.":
                    outcome = "unconfirmed"
                case "The model returned incomplete or incompatible data": outcome = "model_format"
                default: outcome = task.awaitingInstruction == true ? "ready" : "stopped"
                }
                trace(
                    "ended=\(site.name) outcome=\(outcome) flags=\(flags.joined(separator:",")) preview=\(task.preview != nil)"
                )
                return task
            }
            guard live, let prompt = task.confirmation, task.state == .waitingForUser,
                task.metrics["screenshots_transmitted"]?.double == 0
            else { throw Failure.approval }
            let page = try InteractionPage(task, origin: site.origin)
            let calls = try GeneralUsage(task.metrics, luna: true).calls
            guard !follow, task.goal == site.entry.goal, prompt.expiresAt > Date().timeIntervalSince1970,
                record.nonces.insert(prompt.nonce).inserted,
                record.seen.insert(page.observation).inserted,
                calls > record.lastCalls,
                let permit = site.permit(prompt, view: page, used: record.used, first: record.first)
            else {
                trace("withheld=\(site.name) verb=\(prompt.verb.rawValue) followup=\(follow)")
                record.rejected = true
                return task
            }
            guard let source = prompt.proposedBy else { throw Failure.approval }
            try TrialAttribution.requirePlanner(source)
            let dispatch = InteractionDispatch(permit, source: source)
            if record.first == nil { record.first = page }
            record.last = page
            record.lastCalls = calls
            try camera?.action(site, dispatch)
            try check(site, starting: true)
            try await client.approve(id: id, nonce: prompt.nonce, allow: true)
            record.used.append(permit)
            record.approvals.append(dispatch)
        }
        throw Failure.timeout
    }

    func evaluate(_ site: InteractionSite, provider: Provider) async throws -> Bool {
        let entry = site.entry
        try camera?.begin(site)
        let id = try await create(site, provider: provider)
        var record = Record()
        let first = try await collect(id, site: site, record: &record)
        var result = first
        let primary = try? InteractionPage(first, origin: site.origin)
        var ok =
            first.awaitingInstruction == true && first.state == .waitingForUser && !record.rejected
            && primary != nil
        if live {
            let mutations = record.used.map(\.verb)
            let steps = try await evidence(first)
            trace("actions=\(site.name) verified=\(steps?.joined(separator:",") ?? "incomplete")")
            ok =
                ok && first.goal == entry.goal
                && steps?.filter { !["read", "extract", "wait"].contains($0) } == mutations
                && site.validInputCount(mutations.count)
            var second: InteractionPage?
            if let followup = entry.followup, ok {
                if site.name == "hours" {
                    trace("idle_seconds=90 keeping_one_private_page")
                    try await Task.sleep(for: .seconds(90))
                }
                try check(site, starting: true)
                try await client.followup(id: id, goal: followup, readyAt: first.updatedAt)
                result = try await collect(id, site: site, record: &record, follow: true)
                let all = try await evidence(result)
                second = try? InteractionPage(result, origin: site.origin)
                ok =
                    !record.rejected && result.goal == followup && result.awaitingInstruction == true
                    && result.state == .waitingForUser && second != nil
                    && second?.generation == primary?.generation
                    && second?.observation != primary?.observation && all == (steps ?? []) + ["read"]
                    && (site.name != "hours" || result.previousQuestion == entry.goal)
            }
            let usage = try GeneralUsage(result.metrics, luna: true)
            charged += usage.cost
            calls += usage.calls
            guard charged <= limit else { throw Failure.evidence }
            let response = second != nil ? result.summary : nil
            if let fixture = site.fixture {
                let score = try fixture.score(entry)
                let correct = score.correct(response)
                trace(
                    "score=\(site.name) stored=\(score.passed) commits=\(score.writes) clicks=\(score.clicks) rejected=\(score.rejected) answer=\(correct)"
                )
                ok =
                    ok && score.passed && score.writes == entry.expectedWrites && score.rejected == 0
                    && score.clicks == record.used.filter({ $0.verb == "click" }).count && correct
                    && (entry.followup == nil) == (score.answer == nil)
            } else if let primary {
                if site.listOutcome != nil {
                    let commitsMatch = ok && PracticeList.commits(record.used, match: primary)
                    trace("commits=\(site.name) corroborated=\(commitsMatch)")
                    ok = commitsMatch
                }
                if site.name == "hours" {
                    let firstMatches = InteractionSite.closingTime(
                        first.summary, friday: true, page: primary)
                    let secondMatches =
                        second.map { InteractionSite.closingTime(response, friday: false, page: $0) }
                        ?? false
                    trace("times_correct=\(firstMatches)/\(secondMatches)")
                }
                let correct = site.publicResult(
                    before: record.first, last: record.last, end: primary, summary: first.summary,
                    second: second, reply: response)
                trace("score=\(site.name) matched=\(correct)")
                ok = ok && correct
            } else {
                ok = false
            }
        } else if let primary {
            let verify = try await evidence(first)
            let candidates = entry.permits.filter { !primary.ids($0.role, $0.text).isEmpty }
            trace(
                "loaded=\(site.name) rows=\(primary.rows.count) visible_permits=\(candidates.count) receipts=\(verify?.count ?? 0)"
            )
            let editable =
                site.listOutcome != nil ? PracticeList.empty(primary) : !candidates.isEmpty
            ok =
                ok && verify == ["read"] && (entry.readOnly || editable)
                && (site.name != "form" || candidates.count == 2)
        } else {
            ok = false
        }
        if result.awaitingInstruction == true && result.state == .waitingForUser {
            try await client.control(.finishWorkspace, id: id)
        } else if !result.state.isTerminal {
            try await client.control(.cancel, id: id)
        }
        let after = try await client.snapshot()
        guard let last = after.tasks.first(where: { $0.id == id }), last.state.isTerminal else {
            throw Failure.evidence
        }
        ok = ok && last.state == .completed
        try camera?.finish(site, passed: ok, approvals: record.approvals)
        done.insert(id)
        trace("result=\(site.name) ok=\(ok) elapsed=\(started.duration(to:.now))")
        return ok
    }
}
