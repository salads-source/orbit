import Foundation
import OrbitCore
import OrbitKeychain

/// Build and validate the whole request before asking macOS for any keys.
/// Only this one submission shares a read when the two roles are identical.
@MainActor enum ProviderAccess {
    static func configure(
        _ draft: Start, settings: Preferences, offline: Bool, credentials: CredentialSession,
        current: () -> Bool
    ) async throws -> Start {
        let planner = offline ? ProviderKind.mock : settings.provider
        let decision = offline || draft.followCues ? nil : settings.decision
        let revision = credentials.revision
        func check() throws {
            try Task.checkCancellation()
            guard revision == credentials.revision, current() else { throw CancellationError() }
        }
        func prepare(_ kind: ProviderKind) throws -> Provider {
            let profile = settings.profiles[kind] ?? Profile()
            if draft.policy.shareImage && kind != .mock && (kind == .apple || !profile.vision) {
                throw UserIssue(
                    "Turn off sanitised images in Privacy or choose a vision provider for each role.")
            }
            return try profile.prepared(kind, localOnly: settings.localOnly)
        }
        func authorize(_ model: Provider) async throws -> Provider {
            if model.kind == .mock || model.kind == .apple { return model }
            try check()
            let profile = settings.profiles[model.kind] ?? Profile()
            let key = try await credentials.get(profile.account(model.kind))
            try check()
            return try profile.configuration(model.kind, key: key, localOnly: settings.localOnly)
        }

        try check()
        var request = draft
        request.provider = try prepare(planner)
        request.decision = try decision.map(prepare)
        try request.applyCostLimit(settings.maxCostUsd)
        request.provider = try await authorize(request.provider)
        if let secondary = request.decision {
            if planner == secondary.kind {
                request.decision = request.provider
            } else {
                request.decision = try await authorize(secondary)
            }
        }
        try check()
        return request
    }
}
