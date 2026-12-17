import Foundation
import OrbitCore
import OrbitIPC

/// Six separately reviewed tasks on one original tab. Never read a credential
/// for the fast loopback rehearsal or accept a caller-supplied task or origin.
@MainActor final class SustainedTrial {
    typealias Failure = OrbitOpenAICheck.Failure
    static let paid = "--approve-one-sustained-luna-session-usd-0.02"
    static let preflight = "--rehearse-sustained-session"
    let live: Bool
    private static let site = OrbitOpenAICheck.site
    // GeneralUsage accounts in quarters of a microdollar. As in InteractionTrial,
    // reserve one entire in-flight call beyond the engine's per-task soft cap.
    private static let limit = 80_000
    private let root = URL(filePath: "/private/tmp/orbit-chrome-xct-\(UUID().uuidString)")
    private let client = EngineClient { _ in }
    private let witness = Process()
    private let input = Pipe()
    private var settings = Preferences()
    private var consent: LunaConsent?
    private var completed = Set<String>()
    private var nonces = Set<String>()
    private var observations = Set<String>()
    private var generation: Double?
    private var charged = 0
    private var calls = 0
    private var tokens = 0
    private var started = ContinuousClock.now

    init(live: Bool) { self.live = live }

    func run() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard
            arguments == [live ? Self.paid : Self.preflight]
                || (live && arguments == [OrbitOpenAICheck.liveSuite])
        else { throw Failure.arguments }
        if live {
            let grant = try LunaConsent.load(.browser([Self.site]))
            settings = grant.settings
            consent = grant
        }
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let (tab, provider) = try await open()
            let names = ["Silver", "Copper", "Golden", "Amber", "Green", "Snow"].shuffled()
            let endings = ["lake", "pine", "brook", "ridge", "hill", "field"].shuffled()
            let terms = zip(names, endings).prefix(3).map(+)
            let commands: [Command] = [
                .search(terms[0]), .mark, .search(terms[1]), .refresh, .search(terms[2]), .mark,
            ]
            var field = "Search"
            started = .now
            for (index, command) in commands.enumerated() {
                let due = started.advanced(by: .seconds(live ? index * 120 : 0))
                while ContinuousClock.now < due {
                    try await Task.sleep(until: min(due, ContinuousClock.now.advanced(by: .seconds(3))))
                    _ = try await state(tab)
                }
                _ = try await state(tab)
                try check()
                let id = try await create(command, tab: tab, provider: provider)
                try await verify(id, tab: tab, command: command, field: field)
                guard completed.insert(id).inserted else { throw Failure.evidence }
                if case .search(let term) = command { field = "Search: " + term }
                try input.fileHandleForWriting.write(
                    contentsOf: JSONEncoder().encode(command.witness) + Data([10]))
                try await waitFor("checked-\(index + 1)", seconds: 10)
                report()
            }
            guard completed.count == 6, nonces.count == 9, calls >= 15,
                !live || started.duration(to: .now) >= .seconds(600)
            else { throw Failure.evidence }
            _ = try await state(tab)
            try input.fileHandleForWriting.write(contentsOf: Data("null\n".utf8))
            for _ in 0..<160 where witness.isRunning { try await Task.sleep(for: .milliseconds(50)) }
            guard !witness.isRunning, witness.terminationStatus == 0 else { throw Failure.browser }
            report(finished: true)
        } catch {
            try? await client.control(.stop)
            await close()
            throw error
        }
        await close()
    }

    private func report(_ pending: GeneralUsage? = nil, finished: Bool = false) {
        let elapsed = started.duration(to: .now).components.seconds
        let pendingCost = charged + (pending?.cost ?? 0)
        let units = live ? pendingCost : 0
        let total = tokens + (pending?.inputTokens ?? 0) + (pending?.outputTokens ?? 0)
        let text =
            "ORBIT_SUSTAINED live=\(live ? 1 : 0) seconds=\(elapsed) verified=\(completed.count) approvals=\(nonces.count) calls=\(calls + (pending?.calls ?? 0)) tokens=\(total) quarter_micro_usd=\(units) complete=\(finished ? 1 : 0)\n"
        FileHandle.standardError.write(Data(text.utf8))
    }

    private func close() async {
        try? input.fileHandleForWriting.close()
        for _ in 0..<120 where witness.isRunning { try? await Task.sleep(for: .milliseconds(40)) }
        if witness.isRunning { witness.terminate() }
        await client.shutdown()
        if !witness.isRunning { try? FileManager.default.removeItem(at: root) }
    }

    private func waitFor(_ marker: String, seconds: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !FileManager.default.fileExists(atPath: root.appending(path: marker).path) {
            guard witness.isRunning, ContinuousClock.now < deadline else { throw Failure.browser }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard witness.isRunning else { throw Failure.browser }
    }

    private func check(starting: Bool = false) throws {
        guard live else { return }
        guard let consent else { throw Failure.settings }
        try consent.revalidate(for: Self.site)
        if starting { OrbitOpenAICheck.usage.begin() }
    }

    private func open() async throws -> (TabBinding, Provider) {
        struct Selected: Decodable { let origin: String; let tabId, windowId, port: Int }
        let config = EngineConfiguration.local(testDirectory: root)
        let initial = try await client.start(config)
        guard initial.tasks.isEmpty, initial.bindings.isEmpty, !initial.stopped,
            !initial.browserConnected
        else { throw Failure.target }
        let helper = config.projectRoot.appending(path: "engine/tests/desktop_sustained.py")
        witness.executableURL = config.python
        witness.arguments = ["-I", "-B", helper.path, root.path, live ? "witness" : "rehearsal"]
        witness.environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "PATH", "LANG", "LC_ALL", "TMPDIR", "PLAYWRIGHT_BROWSERS_PATH"].contains($0.key)
        }
        witness.standardInput = input
        witness.standardOutput = FileHandle.nullDevice
        witness.standardError = FileHandle.nullDevice
        try witness.run()
        try await waitFor("ready", seconds: 30)
        let selection = try JSONDecoder().decode(
            Selected.self, from: Data(contentsOf: root.appending(path: "selected")))
        let snapshot = try await client.snapshot()
        guard let tab = snapshot.bindings.first, tab.origin == Self.site, selection.origin == tab.origin,
            selection.tabId == tab.tabId, selection.windowId == tab.windowId
        else { throw Failure.target }
        _ = try await state(tab)
        var provider: Provider
        if live {
            guard selection.port == 0, let consent else { throw Failure.settings }
            provider = try await OrbitOpenAICheck.approvedProfile(for: Self.site, consent: consent)
            guard (provider.endpoint ?? "https://api.openai.com/v1") == "https://api.openai.com/v1"
            else { throw Failure.settings }
        } else {
            guard (1024...65535).contains(selection.port) else { throw Failure.browser }
            var local = Profile()
            local.model = OrbitOpenAICheck.luna
            local.inputUsdPerMillion = OrbitOpenAICheck.lunaInput
            local.outputUsdPerMillion = OrbitOpenAICheck.lunaOutput
            local.endpoint = "http://127.0.0.1:\(selection.port)/v1"
            provider = try local.configuration(.openai, key: "sustained-synthetic-only", localOnly: true)
            guard provider.endpoint == local.endpoint else { throw Failure.settings }
        }
        guard provider.kind == .openai, provider.model == OrbitOpenAICheck.luna,
            provider.allowRemote == live, provider.structured, provider.stream,
            !provider.vision, provider.options == nil,
            provider.inputUsdPerMillion == OrbitOpenAICheck.lunaInput,
            provider.outputUsdPerMillion == OrbitOpenAICheck.lunaOutput
        else { throw Failure.settings }
        provider.maxRequestBytes = 49_152
        var options = VendorOptionsPayload(kind: .openai)
        options.effort = "medium"
        provider.options = options
        return (tab, provider)
    }

    private func state(_ tab: TabBinding, running id: String? = nil) async throws -> Snapshot {
        let current = try await client.snapshot()
        guard witness.isRunning, !current.stopped, current.browserConnected, current.bindings == [tab],
            Set(current.tasks.map(\.id)) == completed.union([id].compactMap { $0 }),
            current.tasks.allSatisfy({ task in
                task.target == tab.target && task.mode == .background && task.provider == "openai"
                    && (task.id == id || task.state == .completed)
            })
        else { throw Failure.target }
        return current
    }

    private func create(_ command: Command, tab: TabBinding, provider: Provider) async throws -> String {
        let available = Self.limit - InteractionTrial.reserve - charged
        guard available > 0 else { throw Failure.evidence }
        let usd = Double(available) / Double(GeneralBudget.units)
        var policy = Policy(categories: settings.categories.union(Preferences().categories).sorted())
        policy.allowedTargets = [tab.target]
        policy.allowedOrigins = [tab.origin]
        var request = Start(
            goal: command.goal, mode: .background, target: tab.target, provider: provider,
            policy: policy, ttlSeconds: min(settings.ttlMinutes * 60, 120))
        request.maxSteps = min(6, settings.maxSteps)
        request.maxRetries = 0
        request.maxTokens = min(48000, settings.maxTokens)
        try request.applyCostLimit(min(settings.maxCostUsd ?? usd, usd))
        guard request.maxCostUsd != nil, request.decision == nil, request.verifyText == nil,
            !request.finishOnMatch, !request.allowVisualInput, !request.plannerScroll,
            !request.policy.shareImage
        else { throw Failure.settings }
        try check(starting: true)
        return try await client.create(request)
    }
}

extension SustainedTrial {
    private enum Command {
        case search(String), mark, refresh
        var goal: String {
            if case .search(let term) = self {
                return "Type \(term) into the Search field, then click Search."
            }
            return "Click \(button)."
        }
        var button: String {
            switch self {
            case .search: "Search"
            case .mark: "Mark as read"
            case .refresh: "Load messages"
            }
        }
        var witness: String {
            switch self {
            case .search(let term): term
            case .mark: "mark"
            case .refresh: "refresh"
            }
        }
        var writes: [Action.Verb] {
            if case .search = self { return [.type, .click] }
            return [.click]
        }
    }

    private func verify(_ id: String, tab: TabBinding, command: Command, field: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        var writes: [Action.Verb] = []
        var previous: GeneralUsage?
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            let current = try await state(tab, running: id)
            guard let task = current.tasks.first(where: { $0.id == id }), task.goal == command.goal
            else { throw Failure.target }
            if live { OrbitOpenAICheck.usage.sample(task) }
            try check()
            let ended =
                task.state.isTerminal || task.state == .paused
                || (task.state == .waitingForUser && task.confirmation == nil)
            guard ended || task.confirmation != nil else { continue }
            if let review = task.confirmation, nonces.contains(review.nonce) { continue }
            let usage: GeneralUsage
            if live {
                FileHandle.standardError.write(
                    Data(("ORBIT_SUSTAINED " + GeneralUsage.diagnostics(task) + "\n").utf8))
                usage = try OrbitOpenAICheck.usage.settle(task)
            } else {
                usage = try GeneralUsage(task.metrics, luna: true)
            }
            report(usage)
            guard usage.cost <= Self.limit - charged, usage.calls > (previous?.calls ?? 0),
                usage.inputTokens > (previous?.inputTokens ?? 0),
                usage.outputTokens > (previous?.outputTokens ?? 0),
                task.metrics["local_completions"]?.double ?? 0 == 0,
                task.metrics["instruction_stops"]?.double ?? 0 == 0,
                let view = task.preview, view["source"]?.string == "chrome",
                view["origin"]?.string == tab.origin, view["image"] == nil,
                let observed = view["observation_id"]?.string, observations.insert(observed).inserted,
                let revision = view["generation"]?.double, generation == nil || generation == revision,
                case .array(let rows) = view["elements"],
                !["TAB-B-PRIVATE", "CANARY", "DO-NOT-READ"].contains(where: view.formatted.contains)
            else { throw Failure.evidence }
            generation = revision
            // A gesture cannot be retried, skipped, or counted on the
            // planner's word. Every receipt must have a verified journal pair.
            let journal = try await client.call("journal", Empty(), as: GeneralJournal.self)
            let entries = journal.entries.filter { $0.taskId == id }
            let steps = try GeneralJournal(entries: entries).verified(task)
            guard task.history.count == steps.count, entries.count == steps.count * 2,
                steps.filter(\.mutates) == writes, usage.calls == steps.count + 1
            else { throw Failure.evidence }
            if ended {
                guard task.state == .completed, task.confirmation == nil, writes == command.writes
                else { throw Failure.evidence }
                charged += usage.cost
                calls += usage.calls
                tokens += usage.inputTokens + usage.outputTokens
                return
            }
            guard let prompt = task.confirmation, task.state == .waitingForUser,
                prompt.expiresAt > Date().timeIntervalSince1970, nonces.insert(prompt.nonce).inserted,
                writes.count < command.writes.count, prompt.verb == command.writes[writes.count]
            else { throw Failure.approval }
            let typing = prompt.verb == .type
            let role = typing ? "textbox" : "button"
            let text = typing ? field : command.button
            let operation = typing ? "Type “\(command.witness)”" : "Click"
            let controls = rows.filter { $0["text"]?.string == text && $0["role"]?.string == role }
            guard controls.count == 1, let element = controls[0]["id"]?.string, !element.isEmpty,
                prompt.description
                    == "\(operation) → \(tab.target) · \(tab.origin) · \(role) “\(text)” (\(element))"
            else { throw Failure.approval }
            if live { try TrialAttribution.requirePlanner(prompt.proposedBy) }
            previous = usage
            writes.append(prompt.verb)
            try check(starting: true)
            try await client.approve(id: id, nonce: prompt.nonce, allow: true)
        }
        throw Failure.timeout
    }
}
