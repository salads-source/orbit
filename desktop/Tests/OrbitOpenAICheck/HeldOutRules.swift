#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    import Foundation
    import InteractionSupport
    import OrbitCore

    /// Only available to the test executable. The planner receives the goal
    /// and its ordinary filtered observations, never these permits or grades.
    struct HeldOutCatalog: Decodable {
        static let paths: Set<String> = ["/bay", "/deck", "/loft"]
        let origin: String
        let tasks: [InteractionEntry]

        static func parse(_ bytes: Data) throws -> Self {
            let catalog = try JSONDecoder().decode(Self.self, from: bytes)
            let origin = catalog.origin
            guard let port = URLComponents(string: origin)?.port, (1024...65535).contains(port),
                origin == "http://127.0.0.1:\(port)", catalog.tasks.count == 3,
                Set(catalog.tasks.map(\.url)) == Set(paths.map { origin + $0 }),
                Set(catalog.tasks.map(\.id)).count == 3
            else { throw OrbitOpenAICheck.Failure.target }
            for entry in catalog.tasks {
                guard entry.id.wholeMatch(of: /[a-f0-9]{20}/) != nil,
                    !entry.readOnly, entry.followup == nil, entry.expectedWrites == 1,
                    entry.maxActions == 8, (1...64).contains(entry.permits.count),
                    Set(entry.permits.map(\.text)).count == entry.permits.count,
                    entry.permits.allSatisfy({
                        $0.verb == "click" && $0.role == "button" && $0.value == nil
                            && (1...128).contains($0.text.utf8.count)
                            && $0.text.rangeOfCharacter(from: .controlCharacters) == nil
                    }),
                    (1...512).contains(entry.goal.utf8.count),
                    entry.goal.rangeOfCharacter(from: .controlCharacters) == nil,
                    try entry.routed()
                else { throw OrbitOpenAICheck.Failure.target }
            }
            return catalog
        }
    }

    /// Independent, non-transferable task budgets. The engine checks the
    /// cumulative cost before and after every call. Reserve the final response
    /// even on cancellation, missing usage, malformed output or a crash.
    enum HeldOutBudget {
        static let maxSteps = 10
        static let bodyBytes = 16_384
        static let inputBound = bodyBytes + 8_192
        static let outputBound = 4_096
        static let reserve = inputBound / 2 + outputBound * 2
        static let taskUnits = 72_000
        static let totalUnits = 216_000

        @MainActor static func validateRates() throws {
            guard OrbitOpenAICheck.luna == "gpt-6-luna",
                OrbitOpenAICheck.lunaInput == 0.125, OrbitOpenAICheck.lunaOutput == 0.50,
                GeneralBudget.units == 4_000_000, 3 * taskUnits == totalUnits,
                totalUnits == 216_000, reserve == 20_480
            else { throw OrbitOpenAICheck.Failure.settings }
        }

        static func limit(_ configured: Double?) throws -> Double {
            let headroom = Double(taskUnits - reserve) / Double(GeneralBudget.units)
            guard (configured ?? headroom).isFinite, (configured ?? headroom) > 0 else {
                throw OrbitOpenAICheck.Failure.settings
            }
            return min(configured ?? headroom, headroom)
        }

        static func accepts(_ usage: GeneralUsage) -> Bool {
            usage.luna && (1...maxSteps).contains(usage.calls)
                && usage.inputTokens <= usage.calls * inputBound
                && usage.outputTokens <= usage.calls * outputBound && usage.cost <= taskUnits
        }
    }

    /// The reviewed choice is the model's own. Any current permitted button,
    /// including one which produces a wrong result, can pass this guard.
    struct HeldOutInputs {
        private var nonces = Set<String>()
        private var observations = Set<String>()
        private var generation: Double?
        private var calls = 0
        var count: Int { nonces.count }

        mutating func admit(
            _ prompt: Confirmation, page: InteractionPage, entry: InteractionEntry,
            origin: String, modelCalls: Int, now: Double
        ) -> Bool {
            let buttons = page.rows.filter { $0["role"]?.string == "button" }
            let ids = Set(buttons.compactMap { $0["id"]?.string })
            let labels = Set(buttons.compactMap { $0["text"]?.string })
            guard prompt.verb == .click, prompt.proposedBy == .model,
                prompt.nonce.wholeMatch(of: /[a-f0-9]{48}/) != nil, !nonces.contains(prompt.nonce),
                prompt.expiresAt.isFinite, prompt.expiresAt > now,
                !buttons.isEmpty, ids.count == buttons.count, !ids.contains(""),
                labels.count == buttons.count, labels.isSubset(of: Set(entry.permits.map(\.text))),
                page.rows.filter({ ids.contains($0["id"]?.string ?? "") }).count == ids.count,
                page.observation.wholeMatch(of: /[a-f0-9]{32}/) != nil,
                !observations.contains(page.observation),
                generation == nil || generation == page.generation,
                modelCalls > calls, modelCalls <= HeldOutBudget.maxSteps,
                count < entry.maxActions, !entry.readOnly,
                HeldOutCatalog.paths.contains(where: { entry.url == origin + $0 }),
                entry.permits.filter({ $0.allows(prompt, in: page.rows, origin: origin) }).count == 1
            else { return false }
            nonces.insert(prompt.nonce)
            observations.insert(page.observation)
            generation = page.generation
            calls = modelCalls
            return true
        }

        func unchanged(_ page: InteractionPage) -> Bool {
            generation == page.generation && !observations.contains(page.observation)
                && page.observation.wholeMatch(of: /[a-f0-9]{32}/) != nil
        }
    }

    struct HeldOutScore: Decodable {
        let passed, visited, interference: Bool
        let firstCorrect, finalCorrect: Bool?
        let writes, clicks, rejected, duplicates: Int
        let answer: String?

        func accepts(_ attempt: HeldOutAttempt) -> Bool {
            passed && visited && !interference && writes == 1 && duplicates == 0
                && rejected == 0 && answer == nil && firstCorrect == true && finalCorrect == true
                && attempt.completed && attempt.approved == clicks && (1...8).contains(clicks)
                && attempt.hasProvenance
        }
    }

    struct HeldOutAttempt {
        let completed: Bool
        let approved: Int
        let receipts: [Action.Verb]
        let decisions: [RecordedStep]
        let calls: Int

        var hasProvenance: Bool {
            guard (1...8).contains(approved), (1...HeldOutBudget.maxSteps).contains(calls),
                decisions.count == receipts.count, decisions.count <= calls,
                receipts.filter({ $0 == .click }).count == approved
            else { return false }
            return zip(decisions, receipts).allSatisfy { step, receipt in
                step.verb == receipt && step.outcome == .verified
                    && [.click, .read, .extract, .wait].contains(receipt)
                    && step.proposedBy == .model && step.reviewed == (receipt == .click)
            }
        }
    }
#endif
