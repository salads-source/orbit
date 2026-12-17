import CryptoKit
import Foundation

public struct Profile: Codable, Equatable, Sendable {
    public var options: VendorOptionsPayload? = nil
    public var inputUsdPerMillion: Double? = nil
    public var outputUsdPerMillion: Double? = nil
    public var model = ""
    public var endpoint = ""
    public var vision = false
    public var stream = true
    public var structured = true
    public var approvedEndpoint: String?
    public init() {}

    public func destination(_ kind: ProviderKind) -> String {
        if !endpoint.isEmpty && kind != .apple && kind != .mock { return endpoint }
        switch kind {
        case .openai: return "https://api.openai.com/v1"
        case .anthropic: return "https://api.anthropic.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1"
        case .openrouter: return "https://openrouter.ai/api/v1"
        case .ollama: return "http://127.0.0.1:11434"
        case .compatible: return ""
        case .mock: return "Local mock"
        case .apple: return "On this Mac"
        }
    }

    public func isLocal(_ kind: ProviderKind) -> Bool {
        kind == .mock || kind == .apple || Self.loopback(destination(kind))
    }

    private static func loopback(_ url: String) -> Bool {
        guard let host = URLComponents(string: url)?.host else { return false }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host.lowercased())
    }

    /// Validate before persisting, so URLs with user info or query credentials never enter defaults.
    public static func validEndpoint(_ endpoint: String) -> Bool {
        guard !endpoint.isEmpty, endpoint.utf8.count <= 1024,
            endpoint.utf8.allSatisfy({ (33...126).contains($0) }),
            !endpoint.contains("\\"), !endpoint.contains("%"),
            let parts = URLComponents(string: endpoint),
            parts.scheme == "https" || (parts.scheme == "http" && loopback(endpoint)),
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
            let host = parts.host, !host.isEmpty, (1...65535).contains(parts.port ?? 443)
        else { return false }
        return true
    }

    /// Credentials are never reused for a new base URL.
    public func account(_ kind: ProviderKind) -> String {
        let fingerprint = SHA256.hash(data: Data(destination(kind).utf8)).map {
            String(format: "%02x", $0)
        }.joined()
        return kind.rawValue + "." + fingerprint
    }

    public func problem(kind: ProviderKind, localOnly: Bool) -> String? {
        if kind == .mock { return nil }
        if kind == .apple { return OnDeviceModel.unavailable }
        if let issue = vendorProblem(kind: kind) { return issue }
        if model.isEmpty || model.unicodeScalars.count > 256
            || model.unicodeScalars.contains(where: { $0.value < 33 || $0.properties.isWhitespace })
        {
            return "Enter a model identifier in Models."
        }
        if !Self.validEndpoint(destination(kind)) {
            return "Set a valid base URL in Models."
        }
        if !isLocal(kind) {
            if localOnly {
                return "Local-only mode is on. Choose a local provider or change Privacy settings."
            }
            if approvedEndpoint != destination(kind) {
                return "Review this provider’s destination in Models before sending any data."
            }
        }
        return nil
    }

    /// Validate both roles and their pricing before making any Keychain request.
    package func prepared(_ kind: ProviderKind, localOnly: Bool) throws -> Provider {
        if kind == .mock { return .init() }
        if let message = problem(kind: kind, localOnly: localOnly) { throw UserIssue(message) }
        if kind == .apple {
            return Provider(kind: .apple, stream: true)
        }
        var provider = Provider(
            kind: kind, model: model, endpoint: endpoint.isEmpty ? nil : endpoint,
            allowRemote: !isLocal(kind), vision: vision, stream: stream)
        provider.structured = structured
        provider.options = options
        provider.inputUsdPerMillion = inputUsdPerMillion
        provider.outputUsdPerMillion = outputUsdPerMillion
        #if DEBUG && ORBIT_OFFICE_TRIAL
            // The opt-in developer harness reserves each possible call before
            // synthesis or browsing. This includes schema and prompt bytes.
            if kind == .openai { provider.maxRequestBytes = 16_384 }
        #endif
        return provider
    }

    public func configuration(_ kind: ProviderKind, key: String?, localOnly: Bool) throws -> Provider {
        var provider = try prepared(kind, localOnly: localOnly)
        if kind == .mock || kind == .apple { return provider }
        if kind != .compatible && kind != .ollama && (key ?? "").isEmpty {
            throw UserIssue("Add a credential in Models before using \(kind.title).")
        }
        provider.apiKey = key
        return provider
    }
}

public struct UserIssue: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct MaskSet: Codable, Equatable, Sendable {
    public var displayLayout: String?
    public var rectangles: [Rect] = []
    public var hidden: [String] = []
    public var enabled = true
    public var referenceWidth: Double?
    public var referenceHeight: Double?
    public init() {}
    public var count: Int { rectangles.count + hidden.count }
}

public struct Preferences: Codable, Sendable, Equatable {
    /// Explicit launch opt-in, never a saved destination, cloud grant, file
    /// permission, or active task. The window must be visible before use.
    public struct LiveStartup: Codable, Equatable, Sendable {
        public let listen, window, image, lookup: Bool
        public init(listen: Bool, window: Bool, image: Bool, lookup: Bool) {
            self.listen = listen
            self.window = window
            self.image = window && image
            self.lookup = lookup
        }
    }
    public var liveStartup: LiveStartup?
    public var maxCostUsd: Double? = nil
    public var onboarded = false
    public var localOnly = true
    public var decision: ProviderKind?
    public var maxSteps = 24
    public var maxRetries = 2
    public var maxTokens = 100000
    public var provider = ProviderKind.mock
    public var profiles: [ProviderKind: Profile] = [:]
    public var categories = Set([
        "email", "phone", "government", "card", "password", "secret", "financial",
    ])
    public var masks: [String: MaskSet] = [:]
    public var shareImage = false
    public var excludedApps: Set<String> = []
    public var sites: Set<String> = []
    public var headless = true
    public var openSitesInChrome = false
    public var planOpenRequests = false
    public var keepWebsiteReady = true
    public var allowWwwRedirect = true
    public var startMode = Mode.dryRun
    public var readOnly = false
    public var quickScroll = false
    public var plannerScroll = false
    public var maxTasks = 3
    public var ttlMinutes = 10
    public var retentionDays = 7
    public var showCommandOnLaunch = true
    public var commandShortcut = Shortcut.space
    public var voiceShortcut = Shortcut.v
    public var speakResponses = false
    public var sendDictation = true
    public var useWhisper = false
    public var whisperModel = "tiny.en"
    public var transcriptionModel: String? = nil
    public var continuousVoice = false
    public var speechLocale = "en-US"
    public var speechRate: Float = 0.5
    public var companionOverlay = true
    public var allowVisualInput = false
    public var autoRestart = false
    public var appearance = Appearance.system
    public init() {}

    public enum Appearance: String, Codable, CaseIterable, Sendable {
        case system, light, dark
    }

    public enum Shortcut: String, Codable, CaseIterable, Sendable {
        case space = "Space", o = "O", v = "V", j = "J", k = "K", backslash = "\\", disabled = "Off"
        public var title: String { self == .disabled ? rawValue : "⌃⌥" + rawValue }
    }

    public var activeProfile: Profile {
        get { profiles[provider] ?? Profile() }
        set { profiles[provider] = newValue }
    }
}
