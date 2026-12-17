import Foundation
import OrbitCore

/// Child tasks get only the unspent part of the original grant. The wall
/// clock covers reviews, credential prompts, resolution and browser startup.
struct SequenceBudget {
    private(set) var limits: Preferences
    let deadline: ContinuousClock.Instant
    private static let unavailable = UserIssue(
        "Orbit couldn’t verify the remaining budget. Later steps were not started.")
    private static let exhausted = UserIssue(
        "This command reached its time, step, token or estimated cost limit.")

    init(_ settings: Preferences, now: ContinuousClock.Instant = .now) {
        limits = settings
        deadline = now.advanced(by: .seconds(settings.ttlMinutes * 60))
    }

    func remainingSeconds(at now: ContinuousClock.Instant = .now) throws -> Int {
        let seconds = Int(now.duration(to: deadline).components.seconds)
        guard seconds > 0, limits.maxSteps > 0, limits.maxTokens > 0,
            limits.maxCostUsd.map({ $0 > 0 }) ?? true
        else { throw Self.exhausted }
        return seconds
    }

    mutating func consume(_ metrics: [String: JSONValue]) throws {
        func count(_ key: String) throws -> Int {
            guard case .int(let n) = metrics[key], n >= 0 else { throw Self.unavailable }
            return n
        }
        guard try count("missing_usage") == 0 else { throw Self.unavailable }
        let calls = try count("combined_model_calls")
        // A deterministic launch/read can bypass planning but still consumes
        // one destination step, so even local-only commands stay bounded.
        let steps = max(1, try count("steps_used"))
        let tokens = try count("combined_tokens")
        let retries = try count("retries")
        var cost = limits.maxCostUsd
        if let cap = cost, calls > 0 {
            guard let used = metrics["combined_estimated_cost_usd"]?.double,
                used.isFinite, used >= 0
            else { throw Self.unavailable }
            cost = cap - used
        }
        guard steps <= limits.maxSteps, tokens <= limits.maxTokens,
            cost.map({ $0 >= 0 }) ?? true
        else { throw Self.exhausted }
        limits.maxSteps -= steps
        limits.maxTokens -= tokens
        limits.maxRetries = max(0, limits.maxRetries - retries)
        limits.maxCostUsd = cost
    }

    mutating func consumeLocalStep(tokens: Int = 0) throws {
        _ = try remainingSeconds()
        guard tokens >= 0, tokens <= limits.maxTokens else { throw Self.exhausted }
        limits.maxTokens -= tokens
        limits.maxSteps -= 1
    }
}
