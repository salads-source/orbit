import Foundation
import OrbitCore
import OrbitIPC

/// A single reviewed, screen-free call. Output has no dispatch authority.
/// Passage replies face a second verbatim check on the original PDF page.
struct PDFReaderPlan: Identifiable {
    enum Operation: String, Encodable { case passage, answer }
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let operation: Operation
    let instruction: String
    let evidence: String
    let provider: ProviderKind
    let profile: Profile
    let page: Int
    let pages: ClosedRange<Int>
    var contentLabel: String {
        pages.count == 1 ? "page \(page)" : "all \(pages.count) pages"
    }
    let scope: CommandScope
    let grounding: AnswerGrounding?
    var destination: String { profile.destination(provider) }

    @MainActor
    static func prepare(
        _ operation: Operation, query: String, excerpt: String, page: Int, pages: ClosedRange<Int>,
        in studio: Studio,
        scope: CommandScope
    ) async throws -> Self {
        let provider = studio.preferences.provider
        guard provider != .mock, provider != .apple, let profile = studio.preferences.profiles[provider]
        else {
            throw UserIssue(
                "Choose a text planner to interpret this page, or highlight an exact phrase in quotes locally."
            )
        }
        _ = try profile.prepared(provider, localOnly: studio.preferences.localOnly)
        guard profile.isLocal(provider) || studio.externalLabels.contains("PUBLIC"),
            studio.labels.contains("PUBLIC"),
            studio.preferences.maxCostUsd == nil
                || (profile.inputUsdPerMillion != nil && profile.outputUsdPerMillion != nil)
        else { throw UserIssue("Check public text access and the chosen planner’s prices.") }
        // Do not split a detector match at a clip boundary. Refuse the whole
        // page if it cannot be reviewed in one pass or contains restricted data.
        guard (1...4096).contains(excerpt.unicodeScalars.count),
            (1...1024).contains(query.unicodeScalars.count)
        else {
            throw UserIssue("Use a shorter question and a page of up to 4,096 characters.")
        }
        let goal = try await studio.protectText(query, document: true)
        let visible = try await studio.protectText(excerpt, document: true)
        guard goal.labels == ["PUBLIC"], visible.labels == ["PUBLIC"],
            goal.text == query, visible.text == excerpt
        else {
            throw UserIssue("This page or instruction contains protected text. No request was sent.")
        }
        let grounding =
            operation == .answer
            ? try AnswerGrounding(request: goal.text, evidence: visible.text, clipping: [false]) : nil
        return Self(
            operation: operation, instruction: goal.text, evidence: visible.text,
            provider: provider, profile: profile, page: page, pages: pages, scope: scope,
            grounding: grounding)
    }

    @MainActor
    func send(
        in studio: Studio, budget: SequenceBudget,
        check: @MainActor () async throws -> Void,
        willSend: @MainActor () throws -> Void
    ) async throws -> SuggestionResult {
        try await check()
        _ = try budget.remainingSeconds()
        let key = try await studio.credentials.get(profile.account(provider))
        try Task.checkCancellation()
        try await check()
        var approved = try profile.configuration(
            provider, key: key, localOnly: studio.preferences.localOnly)
        approved.vision = false
        let request = SuggestionRequest(
            id: id, operation: operation, instruction: instruction, evidence: evidence,
            provider: approved, policy: studio.textPolicy("local-text"),
            labels: ["PUBLIC"], externalLabels: ["PUBLIC"], approved: true,
            maxTokens: budget.limits.maxTokens, maxCostUsd: budget.limits.maxCostUsd)
        let timeout = min(try budget.remainingSeconds(), 45)
        try willSend()
        let result = try await studio.client.call(
            "suggest_goal", request, as: SuggestionResult.self,
            timeout: .seconds(timeout))
        guard result.steps.isEmpty, result.metrics["combined_model_calls"]?.double == 1,
            result.metrics["screenshots_transmitted"]?.double == 0
        else { throw UserIssue("The response didn’t match this text-only request.") }
        return result
    }

    @MainActor
    func cancel(in studio: Studio) {
        struct Cancel: Encodable, Sendable { let id: String }
        let client = studio.client
        Task(priority: .high) {
            _ = try? await client.call(
                "cancel_suggestion", Cancel(id: id), as: Empty.self, timeout: .seconds(2))
        }
    }
}
