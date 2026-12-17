import Foundation
import OrbitCapture
import OrbitCore

extension Studio {
    /// Resolve names locally before allowing Automatic to use a front window
    /// or ready workspace. This phase must never query AX or launch an app.
    func reviewComparison(
        _ request: String, candidates: [String], preview: Bool,
        fallback: @escaping @MainActor () -> Void
    ) {
        let original = CommandScope(self)
        launching = true
        run { [self] in
            var matches: [String: CommandApp] = [:]
            let unclear = UserIssue(
                "I couldn’t identify each app. Name two to five different installed apps, or say “in this window” to compare items here."
            )
            do {
                for name in candidates {
                    do {
                        let app = try await environment.named(name)
                        guard
                            app.name.caseInsensitiveCompare(name) == .orderedSame
                                || CommandIntent.isMailAlias(name)
                        else { throw unclear }
                        matches[name] = app
                    } catch is CommandEnvironment.MissingApplication {
                        // A pair of ordinary subjects can still use the normal route.
                    } catch { throw unclear }
                    guard original == CommandScope(self), !emergency, connection == .online else {
                        throw CancellationError()
                    }
                }
                launching = false
                guard canDispatch else { return }
                if matches.isEmpty {
                    guard
                        request.range(
                            of: #"\b(?:apps?|applications?)\b"#,
                            options: [.caseInsensitive, .regularExpression]
                        ) == nil
                    else { throw unclear }
                    fallback()
                    return
                }
                guard Set(matches.values.map(\.bundle)).count == candidates.count else { throw unclear }
                guard mode != .autonomous || preview else {
                    throw UserIssue("Use Background or Guide to compare application windows.")
                }
                let browsers = isTesting ? [] : DisplaySafety.webHandlers
                for app in matches.values {
                    try checkAutomaticAccess(to: app)
                    guard app.pid != nil else {
                        throw UserIssue(
                            "Open \(app.name) first. A read-only comparison cannot launch it.")
                    }
                    guard !DisplaySafety.isBrowser(app.bundle, registered: browsers)
                    else {
                        throw UserIssue(
                            "Use permitted apps for a comparison. For web pages, name the exact addresses."
                        )
                    }
                }
                let steps =
                    candidates.map {
                        GoalStep(tool: .application, target: $0, instruction: "Read the visible text")
                    } + [GoalStep(tool: .answer)]
                let plan = try TaskOutline(steps: steps, userText: request)
                if preview || mode == .dryRun {
                    previewingWebsite = true
                    routePreview =
                        candidates.joined(separator: " → ")
                        + "\nReview the visible text before asking for an answer. No window was read."
                } else if let review = startInquiry(request) {
                    review.comparisonApps = matches
                    review.configure(plan)
                }
            } catch {
                launching = false
                if original == CommandScope(self), canDispatch { throw error }
            }
        }
    }
}
