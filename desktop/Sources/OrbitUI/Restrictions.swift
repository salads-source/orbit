import Foundation
import OrbitCapture
import OrbitCore
import OrbitIPC

extension Preferences {
    var excludesChrome: Bool {
        excludedApps.contains { bundle in
            let value = bundle.lowercased()
            return value == "com.google.chrome" || value.hasPrefix("com.google.chrome.")
                || value == "org.chromium.chromium"
        }
    }
}

@MainActor extension Studio {
    func revokeUnpublished(scope: String? = nil) {
        for id in awaitingSnapshot {
            guard let current = activeScopes[id] else { continue }
            if scope == nil || current == scope || current.hasPrefix("display:")
                || (runPolicy[id]?.allowedOrigins.count ?? 0) > 1
                || (current.hasPrefix("native:") && scope?.hasPrefix("http") == true)
                || (current.hasPrefix("native:") && scope?.hasPrefix("display:") == true)
            {
                control(.revoke, id)
            }
        }
    }

    /// Apply changes at the settings boundary, even when the original pane is gone.
    /// Withdrawals cover completed observations and in-flight task submissions.
    func enforceRestrictions(previous: Preferences) {
        if previous != preferences && orderedRun != nil {
            endDestinations("Settings changed. Review the remaining destinations.", cancelChild: true)
        }
        if (previous.quickScroll && !preferences.quickScroll)
            || (previous.plannerScroll && !preferences.plannerScroll)
            || (!previous.readOnly && preferences.readOnly)
        {
            quickScrollEpoch = UUID()
            if connection == .online {
                for id in unpublishedScrolls { control(.pause, id) }
                for task in snapshot.tasks
                where (task.directScroll == .immediate || task.plannerScroll == true)
                    && task.active && task.awaitingInstruction != true
                {
                    control(.pause, task.id)
                }
            }
        }
        if (previous.shareImage && !preferences.shareImage)
            || previous.categories != preferences.categories
        {
            updateLivePolicies()
        }
        let sitesChanged = previous.sites != preferences.sites
        let redirectRevoked = previous.allowWwwRedirect && !preferences.allowWwwRedirect
        let excluded = preferences.excludedApps.subtracting(previous.excludedApps)
        let local = !previous.localOnly && preferences.localOnly
        let revokeVisual = previous.allowVisualInput && !preferences.allowVisualInput
        guard sitesChanged || !excluded.isEmpty || local || revokeVisual || redirectRevoked else {
            return
        }
        policyRevision += 1
        guard connection == .online else { return }
        revokeUnpublished()
        if sitesChanged || (!previous.excludesChrome && preferences.excludesChrome) {
            run { [self] in _ = try await client.call("end_learning", Empty(), as: Empty.self) }
        }
        let handlers = sitesChanged && !isTesting ? DisplaySafety.webHandlers : []
        for task in snapshot.tasks {
            let target = task.target
            var revoke = false
            if target.hasPrefix("native:") {
                let bundle = String(target.dropFirst(7))
                revoke =
                    excluded.contains(bundle)
                    || (sitesChanged && DisplaySafety.isBrowser(bundle, registered: handlers))
            } else if target.hasPrefix("display:") {
                revoke = !excluded.isEmpty
            } else if target == "web" || target.hasPrefix("chrome:") {
                let scope = activeScopes[task.id] ?? task.preview?["origin"]?.string ?? ""
                revoke =
                    (target.hasPrefix("chrome:") && preferences.excludesChrome)
                    || (redirectRevoked && pendingLandings[task.id] != nil)
                    || (sitesChanged
                        && (!preferences.sites.contains(scope)
                            || (runPolicy[task.id]?.allowedOrigins.count ?? 0) > 1))
            }
            if !task.state.isTerminal {
                let endpoints = remoteEndpoints[task.id]
                let mayUseRemote = endpoints.map { !$0.isEmpty } ?? true
                revoke = revoke || (local && mayUseRemote) || (revokeVisual && task.mode == .companion)
            }
            if revoke { control(.revoke, task.id) }
        }
    }
}
