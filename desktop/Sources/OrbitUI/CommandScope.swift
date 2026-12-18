import Foundation
import OrbitCapture
import OrbitCore

/// Continuation can reuse a live workspace, never a different execution
/// authority. Deliberately retain no raw goal, URL path or transcription.
struct ContinuationAuthority: Equatable {
    let mode: Mode
    let settings: Preferences
    let labels: [String]
    let externalLabels: [String]
    let revision: Int
    let credentialRevision: UUID

    init(_ scope: CommandScope) {
        mode = scope.mode
        // Scroll permission belongs to the next exact command, never to the
        // whole workspace. Turning it off must leave a ready page usable.
        var workspace = scope.settings
        workspace.quickScroll = false
        workspace.plannerScroll = false
        settings = workspace
        labels = scope.labels
        externalLabels = scope.externalLabels
        revision = scope.revision
        credentialRevision = scope.credentialRevision
    }
}

/// Bind remote approvals and transcriptions to the visible command and its exact data permissions.
/// This value is never encoded, logged or sent to the engine.
struct CommandScope: Equatable {
    let route: ResolvedCommand?
    let session: UUID
    let liveID: UUID?
    let openedWindow: UUID?
    let readerTurn: UUID?
    let arrowTurn: UUID?
    private(set) var foreground: UUID?
    let readyWorkspace: String?
    let target: String
    let mode: Mode
    let window: UUID?
    let application: URL?
    let display: DisplaySelection?
    let tab: TabBinding?
    let address: String
    let draft: String
    let check: String
    let finishOnMatch: Bool
    let followup: String?
    let settings: Preferences
    let labels: [String]
    let externalLabels: [String]
    let patterns: String
    let revision: Int
    let endpoints: [String]
    let generation: UUID
    let credentialRevision: UUID

    /// Used only for a question to a validated private browser or a pinned
    /// Live window. Ordinary approvals and routing retain strict equality.
    func differsOnlyByForeground(from other: Self) -> Bool {
        guard foreground != nil, other.foreground != nil, foreground != other.foreground,
            target == "automatic", readyWorkspace != nil, followup == nil
        else { return false }
        var copy = self
        copy.foreground = other.foreground
        return copy == other
    }

    /// A named player stays bound to its own process while the user checks
    /// the speaker in Spotify. This exception never applies to a UI target.
    func matchesPlayerReview(_ other: Self) -> Bool {
        guard mode == .background, target == "automatic", liveID != nil, followup == nil,
            route == nil, foreground != nil, other.foreground != nil
        else { return false }
        var copy = self
        copy.foreground = other.foreground
        return copy == other
    }

    /// An explicitly named, already bound background window is independent
    /// of the front app. No other edit or authority change survives lookup.
    func matchesAfterLookup(_ other: Self, intent: CommandIntent, route: ResolvedCommand) -> Bool {
        guard case .application = intent, route.mode == .background,
            route.native?.window != nil, target == "automatic", followup == nil,
            foreground != nil, other.foreground != nil
        else { return self == other }
        var copy = self
        copy.foreground = other.foreground
        return copy == other
    }

    @MainActor init(_ studio: Studio, route: ResolvedCommand? = nil) {
        self.route = route
        session = studio.commandSession
        liveID = studio.live.id
        openedWindow = studio.live.appWindow.revision
        readerTurn = studio.reader.turn
        arrowTurn = studio.arrows.turn
        readyWorkspace = studio.readyWorkspace
        foreground =
            route == nil && studio.target == "automatic" && studio.followup == nil
            ? studio.foregroundRevision : nil
        target = studio.target
        mode = studio.mode
        window = studio.nativeWindowId
        application = studio.applicationURL
        display = studio.displaySelection
        tab = route?.binding ?? studio.snapshot.bindings.first { $0.target == studio.target }
        address = studio.address
        draft = studio.draft
        check = studio.verifyText
        finishOnMatch = studio.finishOnMatch && studio.offersEarlyCompletion
        followup = route?.continuation ?? studio.followup
        settings = studio.preferences
        labels = studio.labels
        externalLabels = studio.externalLabels
        patterns = studio.customPatterns
        revision = studio.policyRevision
        endpoints = studio.recipients(for: followup)
        generation = studio.cancellationGeneration
        credentialRevision = studio.credentials.revision
    }
}
