import Foundation
import OrbitCapture
import OrbitCore

/// Bind remote approvals and transcriptions to the visible command and its exact data permissions.
/// This value is never encoded, logged or sent to the engine.
struct CommandScope: Equatable {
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

    @MainActor init(_ studio: Studio) {
        target = studio.target
        mode = studio.mode
        window = studio.nativeWindowId
        application = studio.applicationURL
        display = studio.displaySelection
        tab = studio.snapshot.bindings.first { $0.target == studio.target }
        address = studio.address
        draft = studio.draft
        check = studio.verifyText
        finishOnMatch = studio.finishOnMatch && studio.offersEarlyCompletion
        followup = studio.followup
        settings = studio.preferences
        labels = studio.labels
        externalLabels = studio.externalLabels
        patterns = studio.customPatterns
        revision = studio.policyRevision
        endpoints = studio.remoteRecipients
        generation = studio.cancellationGeneration
        credentialRevision = studio.credentials.revision
    }
}
