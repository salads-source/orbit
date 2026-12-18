#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    import Foundation
    import InteractionSupport
    import OrbitCore

    /// Pure offline checks. No real assignments, credentials, engine,
    /// network, user preferences or file access on this path.
    @MainActor enum HeldOutChecks {
        typealias Failure = OrbitOpenAICheck.Failure
        private static let origin = "http://127.0.0.1:32100"

        static func run() throws {
            let catalog = try parsing()
            try profiles()
            for sample in catalog.tasks {
                try limits(sample)
                try boundaries(sample)
            }
            try scoring()
            print("Synthetic held-out guard passed · catalog, budget, approval and scoring")
        }

        private static func parsing() throws -> HeldOutCatalog {
            let tasks: [[String: Any]] = HeldOutCatalog.paths.sorted().enumerated().map { i, path in
                [
                    "id": String(repeating: String(i), count: 20),
                    "url": origin + path, "goal": "Adjust the sample board.",
                    "readOnly": false, "maxActions": 8, "expectedWrites": 1,
                    "permits": ["This", "Other"].map {
                        ["verb": "click", "role": "button", "text": $0]
                    },
                ]
            }
            func parse(_ entries: [[String: Any]], host: String) throws -> HeldOutCatalog {
                try HeldOutCatalog.parse(
                    JSONSerialization.data(withJSONObject: ["origin": host, "tasks": entries]))
            }
            let catalog = try parse(tasks, host: origin)
            for host in [
                "https://127.0.0.1:32100", "http://localhost:32100", origin + "/",
                "http://127.0.0.1:80", origin + "@example.invalid",
            ] {
                let foreign = tasks.map { entry in
                    var copy = entry
                    copy["url"] = (entry["url"] as? String)?.replacingOccurrences(
                        of: origin, with: host)
                    return copy
                }
                guard (try? parse(foreign, host: host)) == nil else { throw Failure.target }
            }
            guard (try? parse(Array(tasks.dropLast()), host: origin)) == nil else {
                throw Failure.target
            }
            let changes: [String: Any] = [
                "id": String(repeating: "1", count: 20), "url": origin + "/bay?other",
                "goal": "", "followup": "Continue.", "readOnly": true,
                "maxActions": 9, "expectedWrites": 2,
                "permits": [["verb": "type", "role": "textbox", "text": "Other"]],
            ]
            for (key, value) in changes {
                var changed = tasks
                changed[0][key] = value
                guard (try? parse(changed, host: origin)) == nil else { throw Failure.target }
            }
            return catalog
        }

        private static func profiles() throws {
            for saved in [GeneralCheck.model, OrbitOpenAICheck.luna] {
                var settings = Preferences()
                settings.provider = .openai
                settings.localOnly = false
                var profile = Profile()
                profile.model = saved
                profile.approvedEndpoint = profile.destination(.openai)
                settings.profiles[.openai] = profile
                let consent = try LunaConsent(scope: .browser([origin]), settings: settings)
                try consent.check(settings, for: origin)
                let configured = try profile.prepared(.openai, localOnly: false)
                var trial = configured
                trial.model = OrbitOpenAICheck.luna
                trial.inputUsdPerMillion = OrbitOpenAICheck.lunaInput
                trial.outputUsdPerMillion = OrbitOpenAICheck.lunaOutput
                let outgoing = try HeldOutTrial.trialProvider(trial)
                guard outgoing.model == OrbitOpenAICheck.luna, consent.settings == settings,
                    consent.settings.activeProfile.model == saved,
                    (try? consent.check(settings, for: origin + "/other")) == nil
                else { throw Failure.settings }
                trial.model = GeneralCheck.model
                settings.localOnly = true
                guard (try? HeldOutTrial.trialProvider(trial)) == nil,
                    (try? consent.check(settings, for: origin)) == nil,
                    (try? LunaConsent(scope: .browser([origin]), settings: settings)) == nil
                else { throw Failure.settings }
            }
        }

        private static func limits(_ entry: InteractionEntry) throws {
            try HeldOutBudget.validateRates()
            var settings = Provider(
                kind: .openai, model: OrbitOpenAICheck.luna, allowRemote: true, stream: true)
            settings.inputUsdPerMillion = OrbitOpenAICheck.lunaInput
            settings.outputUsdPerMillion = OrbitOpenAICheck.lunaOutput
            let provider = try HeldOutTrial.trialProvider(settings)
            var custom = settings
            custom.options = VendorOptionsPayload(kind: .openai)
            var unapproved = settings
            unapproved.endpoint = "https://example.invalid/"
            var alternate = settings
            alternate.model = "other"
            var visual = settings
            visual.vision = true
            var expensive = settings
            expensive.inputUsdPerMillion = 1
            guard provider.options?.effort == "medium",
                [custom, unapproved, alternate, visual, expensive].allSatisfy({
                    (try? HeldOutTrial.trialProvider($0)) == nil
                })
            else { throw Failure.settings }
            let request = try HeldOutTrial.request(entry, origin, Preferences(), provider)
            guard let threshold = request.maxCostUsd, threshold == 0.01288,
                Int((threshold * 4_000_000).rounded()) + HeldOutBudget.reserve == 72_000,
                request.maxRetries == 0, request.maxSteps == 10, request.decision == nil,
                request.policy.allowedOrigins == [origin], request.policy.allowedTargets == ["web"],
                request.headless, request.mode == .autonomous,
                try HeldOutBudget.limit(0.004) == 0.004,
                (try? HeldOutBudget.limit(.nan)) == nil,
                (try? HeldOutBudget.limit(0)) == nil
            else { throw Failure.settings }
            func accepted(
                _ calls: Double, _ input: Double, _ output: Double, retries: Double = 0,
                missing: Double = 0
            ) -> Bool {
                let cost = (input / 2 + 2 * output) / 4_000_000
                let usage = try? GeneralUsage(
                    [
                        "llm_calls": .number(calls), "combined_model_calls": .number(calls),
                        "input_tokens": .number(input), "output_tokens": .number(output),
                        "combined_tokens": .number(input + output), "missing_usage": .number(missing),
                        "incomplete_usage": .number(0), "screenshots_transmitted": .number(0),
                        "retries": .number(retries), "estimated_cost_usd": .number(cost),
                        "combined_estimated_cost_usd": .number(cost),
                    ], luna: true)
                return usage.map(HeldOutBudget.accepts) == true
            }
            guard accepted(1, 24_576, 4096), accepted(10, 64_000, 20_000),
                !accepted(1, 24_577, 4096), !accepted(1, 12, 4097),
                !accepted(10, 64_001, 20_000), !accepted(11, 12, 200),
                !accepted(1, 100, 10, retries: 1), !accepted(1, 100, 10, missing: 1)
            else { throw Failure.evidence }
        }

        private static func boundaries(_ entry: InteractionEntry) throws {
            func page(_ index: Int, generation: Double = 1, duplicate: Bool = false) -> InteractionPage {
                let row: JSONValue = .object([
                    "id": .string("control"), "role": .string("button"), "text": .string("Other"),
                ])
                return InteractionPage(
                    rows: duplicate ? [row, row] : [row], generation: generation,
                    observation: String(repeating: String(index), count: 32))
            }
            func proposal(_ i: Int, _ source: DecisionSource = .model) -> Confirmation {
                var prompt = Confirmation(
                    nonce: String(repeating: String(i), count: 48),
                    description: "Click → web · \(origin) · button “Other” (control)",
                    verb: .click, expiresAt: 100)
                prompt.proposedBy = source
                return prompt
            }
            var inputs = HeldOutInputs()
            func allow(_ prompt: Confirmation, _ view: InteractionPage, _ calls: Int, now: Double = 1)
                -> Bool
            {
                inputs.admit(
                    prompt, page: view, entry: entry, origin: origin, modelCalls: calls, now: now)
            }
            var changed = proposal(1)
            changed = Confirmation(
                nonce: changed.nonce, description: changed.description + " extra",
                verb: .click, expiresAt: 100)
            changed.proposedBy = .model
            guard !allow(changed, page(1), 1),
                !allow(proposal(1, .orderedModel), page(1), 1),
                !allow(proposal(1, .command), page(1), 1), !allow(proposal(1), page(1), 1, now: 101),
                !allow(proposal(1), page(1, duplicate: true), 1),
                allow(proposal(1), page(1), 1), !allow(proposal(1), page(2), 2),
                !allow(proposal(2), page(1), 2), !allow(proposal(2), page(2), 1),
                !allow(proposal(2), page(2, generation: 2), 2)
            else { throw Failure.approval }
            for i in 2...8 {
                guard allow(proposal(i), page(i), i) else { throw Failure.approval }
            }
            guard !allow(proposal(9), page(9), 9), inputs.count == 8 else { throw Failure.approval }
        }

        private static func scoring() throws {
            let good: [String: Any] = [
                "passed": true, "visited": true, "interference": false, "writes": 1,
                "clicks": 5, "rejected": 0, "duplicates": 0, "answer": NSNull(),
                "firstCorrect": true, "finalCorrect": true,
            ]
            func grade(_ object: [String: Any]) throws -> HeldOutScore {
                try JSONDecoder().decode(
                    HeldOutScore.self, from: JSONSerialization.data(withJSONObject: object))
            }
            let verbs: [Action.Verb] = [.click, .extract, .click, .wait, .click, .click, .click]
            func attempt(
                _ source: String = "model", completed: Bool = true, approved: Int = 5,
                drop: Int = 0, review: Bool = true
            ) throws -> HeldOutAttempt {
                let decisions: [[String: Any]] = verbs.dropLast(drop).map {
                    [
                        "verb": $0.rawValue, "outcome": "VERIFIED", "proposedBy": source,
                        "reviewed": $0 == .click && review,
                    ]
                }
                return HeldOutAttempt(
                    completed: completed, approved: approved, receipts: verbs,
                    decisions: try JSONDecoder().decode(
                        [RecordedStep].self, from: JSONSerialization.data(withJSONObject: decisions)),
                    calls: 8)
            }
            let valid = try grade(good)
            let observed = try attempt()
            guard valid.accepts(observed),
                !valid.accepts(try attempt("ordered_model")), !valid.accepts(try attempt("command")),
                !valid.accepts(try attempt(completed: false)), !valid.accepts(try attempt(approved: 4)),
                !valid.accepts(try attempt(drop: 1)), !valid.accepts(try attempt(review: false))
            else { throw Failure.evidence }
            let invalid: [String: Any] = [
                "passed": false, "visited": false, "interference": true, "writes": 2,
                "clicks": 6, "rejected": 1, "duplicates": 1, "answer": "unexpected",
                "firstCorrect": false, "finalCorrect": NSNull(),
            ]
            for (key, value) in invalid {
                var changed = good
                changed[key] = value
                guard try !grade(changed).accepts(observed) else { throw Failure.evidence }
            }
        }
    }
#endif
