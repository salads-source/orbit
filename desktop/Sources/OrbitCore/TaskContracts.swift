import Foundation

public enum Mode: String, CaseIterable, Codable, Sendable, Identifiable {
    case dryRun = "dry_run"
    case guide, autonomous, background, companion
    public var id: Self { self }
    public var title: String {
        switch self {
        case .dryRun: return "Dry run"
        case .guide: return "Guide"
        case .autonomous: return "Autonomous"
        case .background: return "Background"
        case .companion: return "Companion"
        }
    }
    public var symbol: String {
        switch self {
        case .dryRun: return "point.topleft.down.to.point.bottomright.curvepath"
        case .guide: return "lightbulb"
        case .autonomous: return "rectangle.on.rectangle"
        case .background: return "macwindow.on.rectangle"
        case .companion: return "cursorarrow.rays"
        }
    }
}

public enum ProviderKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case mock, apple, openai, anthropic, gemini, openrouter, ollama, compatible
    public var id: Self { self }
    public var title: String {
        switch self {
        case .mock: "Mock · Offline"
        case .apple: "Apple · On device"
        case .openai: "OpenAI"
        case .anthropic: "Anthropic"
        case .gemini: "Google Gemini"
        case .openrouter: "OpenRouter"
        case .ollama: "Ollama"
        case .compatible: "OpenAI compatible"
        }
    }
}

public struct Provider: Encodable, Sendable {
    public var options: VendorOptionsPayload? = nil
    public var maxRequestBytes: Int? = nil
    public var inputUsdPerMillion: Double? = nil
    public var outputUsdPerMillion: Double? = nil
    public let kind: ProviderKind
    public var model: String?
    public var endpoint: String?
    public var apiKey: String?
    public var allowRemote: Bool
    public var vision: Bool
    public var structured: Bool = true
    public var stream: Bool

    public init(
        kind: ProviderKind = .mock, model: String? = nil, endpoint: String? = nil,
        apiKey: String? = nil, allowRemote: Bool = false, vision: Bool = false, stream: Bool = false
    ) {
        self.kind = kind
        self.model = model
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.allowRemote = allowRemote
        self.vision = vision
        self.stream = stream
    }
}

public struct Policy: Codable, Sendable, Equatable {
    public var allowedOrigins: [String] = []
    public var allowedTargets: [String] = []
    public var excludedTargets: [String] = []
    public var maskWidth: Double?
    public var maskHeight: Double?
    public var masks: [Rect]
    public var hiddenIds: [String]
    public var patterns: [String]
    public var categories: [String]?
    public var shareImage: Bool
    public init(
        masks: [Rect] = [], hiddenIds: [String] = [], patterns: [String] = [],
        categories: [String]? = nil, shareImage: Bool = false
    ) {
        self.masks = masks
        self.hiddenIds = hiddenIds
        self.patterns = patterns
        self.categories = categories
        self.shareImage = shareImage
    }
}

/// Only an exact user command may request this one-turn permission.
public enum ScrollReview: String, Codable, Sendable {
    case review, immediate
}

public struct Start: Encodable, Sendable {
    public var directScroll: ScrollReview? = nil
    public var plannerScroll = false
    public var selectionId: String? = nil
    public var openOnly = false
    public var keepReady = false
    public var followCues = false
    public var allowWwwRedirect = false
    public var launchIfNeeded = false
    public var livePreview = false
    public var allowVisualInput = false
    public var maxCostUsd: Double? = nil
    public var verifyText: String? = nil
    public var finishOnMatch = false
    public var labels: [String] = ["PUBLIC"]
    public var externalLabels: [String] = ["PUBLIC"]
    public var decision: Provider?
    public var maxSteps = 24
    public var maxRetries = 2
    public var maxTokens = 100000
    public var goal: String
    public var mode: Mode
    public var target: String
    public var url: String?
    public var headless: Bool
    public var provider: Provider
    public var policy: Policy
    public var priority: Int
    public var readOnly: Bool
    public var ttlSeconds: Int
    public init(
        goal: String, mode: Mode = .dryRun, target: String = "demo", url: String? = nil,
        headless: Bool = true, provider: Provider = .init(), policy: Policy = .init(),
        priority: Int = 5, readOnly: Bool = false, ttlSeconds: Int = 600
    ) {
        self.goal = goal
        self.mode = mode
        self.target = target
        self.url = url
        self.headless = headless
        self.provider = provider
        self.policy = policy
        self.priority = priority
        self.readOnly = readOnly
        self.ttlSeconds = ttlSeconds
    }
}

public struct BrowserStatus: Codable, Sendable {
    public let profiles: Int
    public let extensionVersion: String?
    public let current: Bool?
    public let openSites: Bool?
}

public struct Snapshot: Codable, Sendable {
    public var browserStatus: BrowserStatus? = nil
    public var recoveryNotice: String? = nil
    public let tasks: [Agent]
    public let bindings: [TabBinding]
    public let browserConnected: Bool
    public let stopped: Bool
    public let maxConcurrency: Int

    public init(
        tasks: [Agent] = [], bindings: [TabBinding] = [], browserConnected: Bool = false,
        stopped: Bool = false, maxConcurrency: Int = 3
    ) {
        self.tasks = tasks
        self.bindings = bindings
        self.browserConnected = browserConnected
        self.stopped = stopped
        self.maxConcurrency = maxConcurrency
    }
}

public struct TabBinding: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let origin: String
    public let tabId: Int
    public let windowId: Int
    public var target: String { "chrome:" + id }
}

/// Local audit metadata is separate from model output and grants. A reviewed
/// action keeps its original source, even if reviewed by a test harness.
public enum DecisionSource: String, Codable, Sendable {
    case model, orderedModel = "ordered_model", apple, mock, command, cues
    case startup, verifier, workflow, other

    public var title: String {
        switch self {
        case .model: "Model planner"
        case .orderedModel: "Model within a requested step"
        case .apple: "On-device planner"
        case .mock: "Offline mock"
        case .command: "Local command"
        case .cues: "Local visual tracking"
        case .startup: "Workspace setup"
        case .verifier: "Local verification"
        case .workflow: "Saved workflow"
        case .other: "Other planner"
        }
    }
}

public struct RecordedStep: Codable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case verified = "VERIFIED", failed = "FAILED", inconclusive = "INCONCLUSIVE"
    }
    public let verb: Action.Verb
    public let outcome: Outcome
    public let proposedBy: DecisionSource
    public let reviewed: Bool
}

public struct Confirmation: Codable, Sendable {
    public let nonce: String
    public let description: String
    public let verb: Action.Verb
    public let expiresAt: Double
    public var proposedBy: DecisionSource? = nil
    /// Additional clicks offered for just this control, bound to this proposal's nonce.
    public var routineNavigation: Int? = nil

    public init(nonce: String, description: String, verb: Action.Verb, expiresAt: Double) {
        self.nonce = nonce
        self.description = description
        self.verb = verb
        self.expiresAt = expiresAt
    }
}

public struct Agent: Codable, Sendable, Identifiable {
    public var decisions: [RecordedStep]? = nil
    /// Never infer eligibility from execution mode on an older engine.
    public var arrowEligible: Bool? = nil
    public var followingCues: Bool? = nil
    public var cueWorkspace: Bool? = nil
    public var previousQuestion: String? = nil
    public var labels: [String]? = nil
    public var directScroll: ScrollReview? = nil
    public var plannerScroll: Bool? = nil
    public var routineNavigation: Int? = nil
    public var awaitingInstruction: Bool? = nil
    public var reusable: Bool? = nil
    public var needsInstruction: Bool? = nil
    /// Older engines omit this field. An explicit restart requirement overrides
    /// recheck and follow-up hints, but leaves cancellation available.
    public var requiresRestart: Bool? = nil
    public enum State: String, Codable, Sendable {
        case created = "CREATED", queued = "QUEUED", planning = "PLANNING", observing = "OBSERVING"
        case executing = "EXECUTING", verifying = "VERIFYING", waitingForUser = "WAITING_FOR_USER"
        case waitingForEvent = "WAITING_FOR_EVENT", paused = "PAUSED"
        case completed = "COMPLETED", failed = "FAILED", cancelled = "CANCELLED"
        public var isTerminal: Bool { self == .completed || self == .failed || self == .cancelled }
        public var label: String {
            switch self {
            case .waitingForUser: return "Needs review"
            case .waitingForEvent: return "Waiting"
            default: return rawValue.capitalized
            }
        }
    }
    public let id: String
    public let goal: String
    public let mode: Mode
    public let target: String
    public let state: State
    public let provider: String
    public let summary: String
    public let createdAt: Double
    public let updatedAt: Double
    public let priority: Int
    public let history: [String]
    public let preview: JSONValue?
    public let confirmation: Confirmation?
    public let rechecking: Bool?
    public let livePreview: Bool?
    public let metrics: [String: JSONValue]
    public var canContinue: Bool { !state.isTerminal && requiresRestart != true }
    public var canFollowUp: Bool { canContinue && livePreview != true }
    public var active: Bool { canContinue && state != .paused }
}
