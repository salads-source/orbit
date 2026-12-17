import Foundation
import OrbitCore
import OrbitIPC

extension CatalogueCheck {
    private struct Request: Encodable, Sendable {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let operation = "answer"
        let instruction: String
        let evidence: String
        let provider: Provider
        let policy: Policy
        let labels = ["PUBLIC"]
        let externalLabels = ["PUBLIC"]
        let approved = true
        let maxTokens = 4096
        let maxCostUsd: Double
    }

    private struct Answer: Decodable, Sendable {
        let body: String
        let metrics: [String: JSONValue]
    }

    /// Standard pricing only. Reserve 16k input tokens even though the only
    /// variable input is <= 3,600 UTF-8 bytes, and 4,096 output tokens. For
    /// the reserve, price every input token as a 12-hour cache write (2.5x).
    /// 3 * (0.06048 + 0.006048) = $0.199584. No retry on missing usage.
    func compare(_ samples: [Sample], base: Provider) async throws {
        guard samples.count == 3, Set(samples.map(\.book)) == Set([1342, 11, 2701]),
            base.kind == .openai,
            (base.endpoint ?? "https://api.openai.com/v1") == "https://api.openai.com/v1",
            base.apiKey?.isEmpty == false, base.allowRemote, base.structured, !base.vision,
            base.options == nil, Self.instruction.utf8.count < 256,
            samples.allSatisfy({ $0.evidence.utf8.count <= 3600 })
        else { throw Failure.settings }
        var reserved = 0
        var estimate = 0.0
        for (index, sample) in samples.enumerated() {
            for turn in 0..<2 {
                let terra = (index + turn) % 2 == 1
                let model = terra ? "gpt-6.1-terra" : "gpt-6-luna"
                let maximum = terra ? 60_480 : 6_048
                guard reserved + maximum <= 250_000 else { throw Failure.evidence }
                reserved += maximum
                var provider = base
                provider.model = model
                provider.stream = false
                let price = terra ? 1.0 : 0.1
                provider.inputUsdPerMillion = price
                provider.outputUsdPerMillion = 5 * price
                let request = Request(
                    instruction: Self.instruction, evidence: sample.evidence, provider: provider,
                    policy: textPolicy, maxCostUsd: Double(maximum) / 1_000_000)
                let run = "\(model) book=\(sample.book)"
                trace("start \(run) reserved_micro_usd=\(reserved)")
                let start = ContinuousClock.now
                let answer: Answer
                do {
                    answer = try await client.call(
                        "suggest_goal", request, as: Answer.self, timeout: .seconds(52))
                } catch IPCError.rejected(let code, let text) {
                    let reasons = [
                        "configuration", "configured credential", "rate or spending",
                        "timed out", "not contact", "valid suggestion", "filtered text", "limit",
                    ]
                    trace(
                        "rejected \(run) code=\(code) reason=\(reasons.first(where: text.contains) ?? "other")"
                    )
                    throw Failure.evidence
                }
                let elapsed = start.duration(to: .now)
                let m = answer.metrics
                guard m["combined_model_calls"]?.double == 1, m["llm_calls"]?.double == 1,
                    m["retries"]?.double == 0, m["screenshots_transmitted"]?.double == 0,
                    m["missing_usage"]?.double == 0, m["incomplete_usage"]?.double == 0,
                    let input = m["input_tokens"]?.double, (1...16000).contains(input),
                    let output = m["output_tokens"]?.double, (1...4096).contains(output),
                    m["combined_tokens"]?.double == input + output,
                    let amount = m["combined_estimated_cost_usd"]?.double,
                    abs(amount - price * (input + 5 * output) / 1_000_000) < 1e-10,
                    amount <= request.maxCostUsd
                else { throw Failure.evidence }
                estimate += amount
                trace(
                    "settled \(run) matched=\(sample.score(answer.body)) input=\(Int(input)) output=\(Int(output)) elapsed=\(elapsed) cumulative_usd=\(estimate)"
                )
            }
        }
    }
}
