import Foundation
import InteractionSupport
import OrbitCore

/// A developer grant is valid only for its original targets and settings.
/// The offline paths never load it or read the saved preferences.
@MainActor struct LunaConsent {
    enum Scope {
        case browser(Set<String>)
        case nativeFixture
        case syntheticFiles
    }

    private let scope: Scope
    let settings: Preferences

    static func load(_ scope: Scope) throws -> Self {
        try Self(scope: scope, settings: preferences())
    }

    private static func preferences() throws -> Preferences {
        guard Brand.bundleIdentifier == "org.orbit.local",
            let bytes = UserDefaults.standard.persistentDomain(forName: Brand.bundleIdentifier)?[
                "orbit.preferences.v1"] as? Data,
            let saved = try? PreferencesArchive.decode(bytes)
        else { throw OrbitOpenAICheck.Failure.settings }
        return saved
    }

    init(scope: Scope, settings: Preferences) throws {
        let profile = settings.activeProfile
        guard settings.provider == .openai, !settings.localOnly, !settings.readOnly,
            profile.structured, profile.stream, OrbitOpenAICheck.trialProfile(profile.model),
            profile.destination(.openai) == "https://api.openai.com/v1",
            profile.approvedEndpoint == profile.destination(.openai)
        else { throw OrbitOpenAICheck.Failure.settings }
        switch scope {
        case .browser(let origins):
            guard !origins.isEmpty, !settings.excludedApps.contains("com.google.Chrome"),
                settings.sites.isEmpty || origins.isSubset(of: settings.sites),
                origins.allSatisfy({ Profile.validEndpoint($0) && settings.masks[$0] == nil })
            else { throw OrbitOpenAICheck.Failure.settings }
        case .nativeFixture:
            guard !settings.excludedApps.contains("org.orbit.fixture"),
                settings.masks[FixtureChannel.target] == nil,
                !settings.masks.contains(where: { key, set in
                    key.hasPrefix("display:") && set.enabled && set.count > 0
                })
            else { throw OrbitOpenAICheck.Failure.settings }
        case .syntheticFiles:
            guard settings.masks["files"] == nil else { throw OrbitOpenAICheck.Failure.settings }
        }
        self.settings = settings
        self.scope = scope
    }

    func check(_ current: Preferences, for target: String) throws {
        let matches: Bool
        switch scope {
        case .browser(let origins): matches = origins.contains(target)
        case .nativeFixture: matches = target == FixtureChannel.target
        case .syntheticFiles: matches = target == "files"
        }
        guard matches, current == settings else { throw OrbitOpenAICheck.Failure.settings }
    }

    func revalidate(for target: String) throws {
        try check(Self.preferences(), for: target)
    }
}

/// Launch-wide diagnostics only. Each suite still enforces its own stricter
/// per-task limit, including a reserve for a final in-flight response.
@MainActor final class LunaUsage {
    private var highest = [String: GeneralUsage]()
    private var calls = [String: Int]()
    private var pending = false
    private var earlierGap = false

    /// Invoked immediately before creating, approving or continuing paid work.
    func begin() {
        earlierGap = earlierGap || pending
        pending = true
    }

    /// An in-flight request can have a call count but no reported token totals.
    /// Keep the previous known charge without treating a missing report as zero.
    func sample(_ task: Agent) {
        if let raw = task.metrics["llm_calls"]?.double, let count = Int(exactly: raw),
            (0...10).contains(count)
        {
            calls[task.id] = max(calls[task.id] ?? 0, count)
        }
        if let usage = try? GeneralUsage(task.metrics, luna: true),
            usage.inputTokens >= (highest[task.id]?.inputTokens ?? 0),
            usage.outputTokens >= (highest[task.id]?.outputTokens ?? 0),
            usage.calls >= (highest[task.id]?.calls ?? 0)
        {
            highest[task.id] = usage
        }
    }

    func settle(_ task: Agent) throws -> GeneralUsage {
        sample(task)
        let usage = try GeneralUsage(task.metrics, luna: true)
        guard let high = highest[task.id], calls[task.id] == usage.calls,
            high.inputTokens == usage.inputTokens, high.outputTokens == usage.outputTokens
        else { throw OrbitOpenAICheck.Failure.evidence }
        pending = false
        return usage
    }

    var summary: String? {
        guard pending || earlierGap || !highest.isEmpty else { return nil }
        let accepted = highest.values.reduce(0) { $0 + $1.cost }
        let settled = highest.values.reduce(0) { $0 + $1.calls }
        let observed = calls.values.reduce(0, +)
        let unknown = pending || earlierGap || observed != settled
        return
            "ORBIT_LUNA known_quarter_micro_usd=\(accepted) known_calls=\(settled) observed_calls=\(observed) unresolved=\(unknown)"
    }
}
