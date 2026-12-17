import Foundation
import OrbitCore
import OrbitIPC

/// Accounting is in quarters of a microdollar to avoid rounding between tasks.
/// A final in-flight call may still be billable after crossing a task's limit.
struct GeneralBudget {
    static let units = 4_000_000
    static let limit = 1_800_000
    // 400,000 input tokens at $0.75/M plus 4,096 output at $4.50/M
    // cost at most $0.318432. Reserve $0.32 before every new request.
    static let reserve = 1_280_000
    private(set) var charged = 0
    var estimatedUSD: Double { Double(charged) / Double(Self.units) }

    func allowance() throws -> Double {
        let available = Self.limit - Self.reserve - charged
        guard available > 0 else { throw OrbitOpenAICheck.Failure.evidence }
        return Double(available) / Double(Self.units)
    }

    mutating func settle(_ usage: GeneralUsage) throws {
        guard usage.cost <= Self.limit - charged else { throw OrbitOpenAICheck.Failure.evidence }
        charged += usage.cost
    }
}

struct GeneralUsage: Encodable {
    let calls: Int
    let inputTokens: Int
    let outputTokens: Int
    // In the dedicated Luna trials account for *every* input at the higher
    // cache-write price and round the aggregate up to a quarter microdollar.
    let luna: Bool
    var cost: Int {
        luna ? (inputTokens + 1) / 2 + 2 * outputTokens : 3 * inputTokens + 18 * outputTokens
    }

    init(_ metrics: [String: JSONValue], luna: Bool = false) throws {
        self.luna = luna
        func count(_ key: String) throws -> Int {
            guard let x = metrics[key]?.double, let n = Int(exactly: x),
                (0...4_000_000).contains(n)
            else { throw OrbitOpenAICheck.Failure.evidence }
            return n
        }
        calls = try count("llm_calls")
        inputTokens = try count("input_tokens")
        outputTokens = try count("output_tokens")
        let exactUnits = luna ? Double(inputTokens) / 2 + 2 * Double(outputTokens) : Double(cost)
        let expected = exactUnits / Double(GeneralBudget.units)
        guard (1...10).contains(calls), (calls...400_000 * calls).contains(inputTokens),
            (calls...4096 * calls).contains(outputTokens),
            try count("combined_model_calls") == calls,
            try count("combined_tokens") == inputTokens + outputTokens,
            try count("missing_usage") == 0, try count("incomplete_usage") == 0,
            try count("retries") == 0, try count("screenshots_transmitted") == 0,
            let sum = metrics["combined_estimated_cost_usd"]?.double,
            let planner = metrics["estimated_cost_usd"]?.double,
            abs(expected - sum) < 1e-10, abs(expected - planner) < 1e-10
        else { throw OrbitOpenAICheck.Failure.evidence }
    }
}

struct GeneralEntry: Decodable {
    let id, url, goal: String
    let readOnly: Bool

    func validate(origin: String) throws {
        guard id.wholeMatch(of: /[a-f0-9]{20}/) != nil,
            !goal.isEmpty, url.hasPrefix(origin),
            url.dropFirst(origin.count).wholeMatch(of: /\/[a-f0-9]{32}\//) != nil,
            try CommandIntent.parse("Open \(url) and \(goal)") == .website(url: url, instruction: goal)
        else { throw OrbitOpenAICheck.Failure.target }
    }
}

struct GeneralPosition: Decodable {
    let passed: Bool
    let writes: Int
    let answer: String?

    func matches(_ summary: String) throws -> Bool? {
        guard let answer else { return nil }
        let prefix = "Model response · "
        guard summary.hasPrefix(prefix) else { return false }
        let reply = String(summary.dropFirst(prefix.count))
        let regex = try NSRegularExpression(
            pattern: #"(?<![A-Za-z0-9_])[A-Za-z]{2}[2-9][A-Za-z]{2}(?![A-Za-z0-9_])"#)
        let tokens = regex.matches(in: reply, range: NSRange(reply.startIndex..., in: reply)).map {
            (reply as NSString).substring(with: $0.range).uppercased()
        }
        return Set(tokens) == [answer]
    }
}

/// Match the trusted receipt fields. A page can control an excerpt after a
/// read, so a textual suffix on its own can never prove verification.
struct GeneralJournal: Decodable, Sendable {
    struct Event: Decodable, Sendable {
        let taskId, actionId, category, recovery, verification: String
    }
    let entries: [Event]

    func verified(_ task: Agent) throws -> [Action.Verb] {
        guard entries.allSatisfy({ $0.taskId == task.id })
        else { throw OrbitOpenAICheck.Failure.evidence }
        let records = Dictionary(grouping: entries, by: \.actionId)
        let proof = records.values.compactMap { rows -> String? in
            guard rows.count == 2, Set(rows.map(\.category)).count == 1,
                rows.contains(where: { $0.recovery == "DISPATCH" }),
                let result = rows.first(where: {
                    $0.recovery == "RESULT" && $0.verification == "VERIFIED"
                })
            else { return nil }
            return result.category
        }
        let history = task.history.compactMap { row -> Action.Verb? in
            let parts = row.components(separatedBy: " · ")
            guard parts.count >= 2, parts[1] == "VERIFIED",
                parts.count == 2 || ["read", "extract"].contains(parts[0])
            else { return nil }
            return Action.Verb(rawValue: parts[0])
        }
        guard proof.sorted() == history.map(\.rawValue).sorted()
        else { throw OrbitOpenAICheck.Failure.evidence }
        return history
    }
}

struct GeneralResult: Encodable {
    let id: String
    let readOnly: Bool
    let state: String
    let elapsedMs: Int
    let usage: GeneralUsage
    let verifiedSteps: Int
    let attemptedSteps: Int
    let approvals: Int
    let writes: Int
    let stateCorrect: Bool
    let answerCorrect: Bool?
    let passed: Bool

    init(
        entry: GeneralEntry, task: Agent, history: [Action.Verb], approvals: [String],
        usage: GeneralUsage, elapsedMs: Int, position: GeneralPosition, journalCount: Int
    ) throws {
        guard (position.answer != nil) == entry.readOnly else { throw OrbitOpenAICheck.Failure.evidence }
        id = entry.id
        readOnly = entry.readOnly
        state = task.state.rawValue
        self.elapsedMs = elapsedMs
        self.usage = usage
        verifiedSteps = history.count
        attemptedSteps = task.history.count
        self.approvals = approvals.count
        writes = position.writes
        let mutations = history.filter(\.mutates)
        let correct =
            position.passed && writes >= 0 && writes <= mutations.count
            && (entry.readOnly ? mutations.isEmpty : writes > 0)
        let response = try position.matches(task.summary)
        stateCorrect = correct
        answerCorrect = response
        passed =
            task.state == .completed && task.confirmation == nil && !history.isEmpty
            && mutations.map(\.rawValue) == approvals && history.count == task.history.count
            && journalCount == history.count * 2 && correct && (response ?? !readOnly)
    }
}

extension GeneralUsage {
    /// Diagnostics must still work when accounting is incomplete. Only exact
    /// engine errors, closed enums and bounded aggregate counters may leave.
    static func diagnostics(_ task: Agent) -> String {
        let outcome: String
        switch task.summary {
        case "The provider declined the configured credential": outcome = "auth"
        case "The provider rate or spending limit was reached": outcome = "rate_limit"
        case "The model service is unavailable": outcome = "unavailable"
        case "Check the provider URL, model and supported features": outcome = "rejected_request"
        case "The model request timed out": outcome = "provider_timeout"
        case "Could not contact the configured provider": outcome = "connection"
        case "The provider returned an unexpected response format. No step ran.": outcome = "format"
        case "The model did not return a single valid JSON object. No step ran.": outcome = "json"
        case "OpenAI declined this request.": outcome = "refused"
        case "OpenAI returned an incomplete response.": outcome = "incomplete"
        case "OpenAI reached the output token limit, including reasoning. Try a shorter request or lower reasoning effort.":
            outcome = "output_limit"
        case "The planner proposed an invalid step. No step ran.": outcome = "invalid_step"
        case "Model usage unavailable. Cannot enforce the estimated cost limit.": outcome = "no_usage"
        case "Estimated task cost limit reached. No further inference is allowed.":
            outcome = "cost_limit"
        case "Task token budget reached. No further inference is allowed.": outcome = "token_limit"
        case "The filtered request exceeds the size limit. Choose a smaller view.":
            outcome = "request_limit"
        case "Target unavailable. Check permissions and reassign.": outcome = "lost"
        case "Privacy check failed. Revalidate the masks and target.": outcome = "privacy"
        default:
            outcome = task.confirmation != nil ? "review" : task.state == .completed ? "done" : "other"
        }
        let counts = [
            "llm_calls", "combined_model_calls", "input_tokens", "output_tokens", "combined_tokens",
            "missing_usage", "incomplete_usage", "retries", "screenshots_transmitted", "steps_used",
            "conflicts", "privacy_redactions", "unverified_completions", "clarifications",
            "negative_feedback", "extra_writes_blocked",
        ].map { key in
            guard let raw = task.metrics[key]?.double, let number = Int(exactly: raw),
                (0...4_000_000).contains(number)
            else { return key + "=na" }
            return "\(key)=\(number)"
        }
        let costs = ["estimated_cost_usd", "combined_estimated_cost_usd"].map { key in
            guard let raw = task.metrics[key]?.double, (0...1).contains(raw) else { return "na" }
            return String(Int((raw * Double(GeneralBudget.units)).rounded()))
        }
        return
            ("stage=snapshot state=\(task.state.rawValue) outcome=\(outcome) history=\(task.history.count) preview=\(task.preview != nil) "
            + "units=\(costs.joined(separator: "/")) " + counts.joined(separator: " "))
    }
}
