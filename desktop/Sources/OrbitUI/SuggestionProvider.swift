import Foundation
import OrbitCore
import OrbitIPC

enum SuggestionKind: String, Codable, Sendable { case outline, draft, answer }

/// Exactly what the user can see on the disclosure surface. The ID is also
/// used to cancel a single in-flight model request if the review disappears.
struct SuggestionReview {
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let operation: SuggestionKind
    let instruction: String
    let evidence: String
    let aliases: [String: String]
    let provider: ProviderKind
    let profile: Profile
    let labels: [String]
    let revision: UUID
    let selectedSources: Set<String>
    let fileStamp: String?
    let otherStamps: [String]
    let requestOnly: Bool
    // Kept on this Mac. The provider receives only the exact text reviewed.
    let grounding: AnswerGrounding?
    var destination: String { profile.destination(provider) }
    var remote: Bool { !profile.isLocal(provider) }
}

struct SuggestionRequest<Operation: Encodable & Sendable>: Encodable, Sendable {
    let id: String
    let operation: Operation
    let instruction: String
    let evidence: String
    let provider: Provider
    let policy: Policy
    let labels: [String]
    let externalLabels: [String]
    let approved: Bool
    let maxTokens: Int
    let maxCostUsd: Double?
}

struct SuggestionResult: Decodable, Sendable {
    let steps: [GoalStep]
    let body: String
    let metrics: [String: JSONValue]
}

extension Studio {
    func offerProvider(
        _ review: LocalInquiry, operation: SuggestionKind, instruction: String, evidence: String = "",
        aliases: [String: String] = [:], clipping: [Bool] = []
    ) throws {
        guard review.current(self), !review.unusable, review.pending == nil,
            review.answering == (operation == .answer),
            operation != .answer || !evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            review.planner == preferences.provider, review.planner != .mock, review.planner != .apple
        else { throw UserIssue("Review the selected provider and start again.") }
        _ = try review.budget.remainingSeconds()
        let profile = preferences.profiles[review.planner] ?? Profile()
        _ = try profile.prepared(review.planner, localOnly: preferences.localOnly)
        if review.budget.limits.maxCostUsd != nil,
            (profile.inputUsdPerMillion == nil || profile.outputUsdPerMillion == nil)
        {
            throw UserIssue("Set both token prices for this planner before using a cost limit.")
        }
        guard review.dataLabels.isSubset(of: labels), !review.dataLabels.contains("CREDENTIAL"),
            profile.isLocal(review.planner) || review.dataLabels.isSubset(of: externalLabels)
        else {
            throw UserIssue(
                "These data categories aren’t allowed for this planner. Check Library or use an on-device model."
            )
        }
        let grounding =
            operation == .answer
            ? try AnswerGrounding(request: instruction, evidence: evidence, clipping: clipping)
            : nil
        review.pending = SuggestionReview(
            operation: operation, instruction: instruction, evidence: evidence, aliases: aliases,
            provider: review.planner, profile: profile, labels: review.dataLabels.sorted(),
            revision: credentials.revision, selectedSources: review.included,
            fileStamp: review.selection?.stamp, otherStamps: review.extraFiles.map(\.id),
            requestOnly: review.requestOnly,
            grounding: grounding)
        review.phase = .provider
    }

    func cancelSuggestion(_ review: LocalInquiry) {
        guard let id = review.inFlight else { return }
        review.inFlight = nil
        struct Cancel: Encodable, Sendable { let id: String }
        let connection = client
        Task(priority: .high) {
            _ = try? await connection.call(
                "cancel_suggestion", Cancel(id: id), as: Empty.self, timeout: .seconds(2))
        }
    }

    func approveSuggestion(_ review: LocalInquiry, id: String) {
        guard review.current(self), !review.busy, !review.unusable, review.phase == .provider,
            let offered = review.pending, offered.id == id
        else { return }
        review.pending = nil
        performLocal(review) { [self] in
            @MainActor func valid() -> Bool {
                review.current(self) && !Task.isCancelled && offered.revision == credentials.revision
                    && offered.provider == preferences.provider
                    && offered.profile == preferences.profiles[offered.provider]
                    && offered.labels == review.dataLabels.sorted()
                    && offered.selectedSources == review.included
                    && offered.fileStamp == review.selection?.stamp
                    && offered.otherStamps == review.extraFiles.map(\.id)
                    && offered.requestOnly == review.requestOnly
                    && review.answering == (offered.operation == .answer)
                    && (!offered.remote
                        || (!preferences.localOnly && review.dataLabels.isSubset(of: externalLabels)))
            }
            // A grant pays for exactly one request. Never retry a failed,
            // cancelled or unpriced generation under the same consent.
            review.unusable = true
            guard valid() else { throw UserIssue("The planner or grant changed. Start again.") }
            _ = try review.budget.remainingSeconds()
            try await validateEvidence(review)
            guard valid() else { throw UserIssue("The planner or grant changed. Start again.") }
            let key: String?
            do {
                key = try await credentials.get(offered.profile.account(offered.provider))
            } catch is CancellationError where !Task.isCancelled && review.current(self) {
                throw UserIssue("The credentials changed. Check the planner and start again.")
            }
            guard valid() else { throw UserIssue("The credentials changed. Review the request again.") }
            try await validateEvidence(review)
            guard valid() else { throw UserIssue("The planner or grant changed. Start again.") }
            var provider = try offered.profile.configuration(
                offered.provider, key: key, localOnly: preferences.localOnly)
            provider.vision = false
            let request = SuggestionRequest(
                id: offered.id, operation: offered.operation, instruction: offered.instruction,
                evidence: offered.evidence, provider: provider, policy: textPolicy("local-text"),
                labels: offered.labels, externalLabels: offered.remote ? offered.labels : ["PUBLIC"],
                approved: true, maxTokens: review.budget.limits.maxTokens,
                maxCostUsd: review.budget.limits.maxCostUsd)
            let time = try review.budget.remainingSeconds()
            review.inFlight = id
            defer { cancelSuggestion(review) }
            let response = try await client.call(
                "suggest_goal", request, as: SuggestionResult.self,
                timeout: .seconds(min(time, 45)))
            review.inFlight = nil
            guard valid() else { throw UserIssue("The proposal is no longer valid.") }
            try review.budget.consume(response.metrics)
            review.spentCalls += Int(response.metrics["combined_model_calls"]?.double ?? 0)
            review.spentTokens += Int(response.metrics["combined_tokens"]?.double ?? 0)
            switch offered.operation {
            case .outline:
                guard response.body.isEmpty else { throw UserIssue("Invalid outline.") }
                let steps = try response.steps.map { step in
                    guard step.tool == .website else { return step }
                    guard let address = offered.aliases[step.target] else {
                        throw UserIssue("The proposed website does not match this request.")
                    }
                    return GoalStep(
                        tool: .website, target: address,
                        instruction: step.instruction)
                }
                let outline = try TaskOutline(steps: steps, userText: review.request)
                review.configure(outline)
            case .draft, .answer:
                guard response.steps.isEmpty, !response.body.isEmpty else {
                    throw UserIssue("Invalid text response.")
                }
                let filtered = try await protectText(response.body)
                try await validateEvidence(review)
                guard valid() else { throw UserIssue("The planner or grant changed. Start again.") }
                review.dataLabels.formUnion(filtered.labels)
                let result = try offered.grounding?.checked(filtered.text) ?? filtered.text
                try review.showResponse(result, provider: offered.provider)
            }
            review.unusable = false
        }
    }
}
