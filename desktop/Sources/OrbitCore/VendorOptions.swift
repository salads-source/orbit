import Foundation

/// Closed set of settings supported by the engine. Nil fields are omitted on the wire.
public struct VendorOptionsPayload: Codable, Equatable, Sendable {
    public enum Thinking: Codable, Equatable, Sendable {
        case enabled(Bool)
        case level(String)

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let flag = try? container.decode(Bool.self) {
                self = .enabled(flag)
            } else {
                self = .level(try container.decode(String.self))
            }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .enabled(let value): try container.encode(value)
            case .level(let name): try container.encode(name)
            }
        }
    }

    public enum Routing: String, CaseIterable, Codable, Sendable { case price, latency, throughput }

    public let kind: ProviderKind
    public var effort: String?
    public var thinkingLevel: String?
    public var only: [String]?
    public var sort: Routing?
    public var numCtx: Int?
    public var seed: Int?
    public var think: Thinking?
    public var includeUsage: Bool?
    public var maxCompletionTokens: Int?

    public init(kind: ProviderKind = .mock) { self.kind = kind }

    public static func levels(_ kind: ProviderKind) -> [String] {
        switch kind {
        case .openai: ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
        case .anthropic: ["low", "medium", "high", "xhigh", "max"]
        case .gemini: ["minimal", "low", "medium", "high", "xhigh"]
        default: []
        }
    }

    public var isEmpty: Bool { self == VendorOptionsPayload(kind: kind) }

    /// Prevent accidental persistence of pasted credentials in the routing fields.
    private static func identifier(_ value: String, maxLength: Int, path: Bool) -> Bool {
        let alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        let allowed = alphabet + (path ? "_./-" : "_-")
        let prefixes = ["sk-", "sk_", "rk-", "AIza", "AKIA", "ghp_", "github_pat_", "xoxb-"]
        return !value.isEmpty && value.utf8.count <= maxLength
            && (!path || value.first.map { alphabet.contains($0) } == true)
            && value.allSatisfy { allowed.contains($0) }
            && !value.contains("..") && !value.contains("//")
            && !prefixes.contains(where: value.hasPrefix)
    }

    public func problem(for provider: ProviderKind) -> String? {
        let invalid = "Reset the model options for this provider."
        guard kind == provider, provider != .mock else { return invalid }
        // Rebuild the permitted subset. Any other populated field indicates an invalid archive.
        var allowed = Self(kind: provider)
        switch provider {
        case .openai, .anthropic:
            guard let effort, Self.levels(provider).contains(effort) else { return invalid }
            allowed.effort = effort
        case .gemini:
            guard let thinkingLevel, Self.levels(provider).contains(thinkingLevel) else {
                return invalid
            }
            allowed.thinkingLevel = thinkingLevel
        case .openrouter:
            if let only {
                guard (1...8).contains(only.count), Set(only).count == only.count,
                    only.allSatisfy({ Self.identifier($0, maxLength: 80, path: true) })
                else {
                    return "Enter up to eight distinct OpenRouter provider IDs, separated by commas."
                }
            }
            allowed.only = only
            allowed.sort = sort
        case .ollama:
            if let numCtx, !(512...262_144).contains(numCtx) {
                return "Context size must be 512 to 262144."
            }
            if let seed, !(0...2_147_483_647).contains(seed) { return "Seed must be 0 to 2147483647." }
            if case .level(let name) = think, !Self.identifier(name, maxLength: 32, path: false) {
                return "Enter a valid level advertised by this Ollama model."
            }
            allowed.numCtx = numCtx
            allowed.seed = seed
            allowed.think = think
        case .compatible:
            if let maxCompletionTokens, !(1...32_768).contains(maxCompletionTokens) {
                return "Completion limit must be 1 to 32768 tokens."
            }
            allowed.includeUsage = includeUsage
            allowed.maxCompletionTokens = maxCompletionTokens
        case .mock: return invalid
        }
        return allowed == self ? nil : invalid
    }

    public static func priceProblem(input: Double?, output: Double?) -> String? {
        switch (input, output) {
        case (nil, nil): return nil
        case (.some(let input), .some(let output))
        where (0...1_000_000).contains(input) && (0...1_000_000).contains(output):
            return nil
        default:
            return
                "Enter both prices in US dollars per million tokens, from 0 to 1,000,000, or leave both blank."
        }
    }
}
