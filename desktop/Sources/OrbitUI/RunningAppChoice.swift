import Foundation
import OrbitCore

/// An explicitly named, already open app that wasn't found under Applications.
/// This identity never grants a launch, crosses IPC or becomes a model tool.
struct RunningAppChoice: Equatable, Sendable {
    let requested: String
    let app: CommandApp

    static let changed = UserIssue(
        "The open app changed or more than one copy matched. Choose the intended application and try again."
    )

    static func unique(_ name: String, among apps: [CommandApp]) throws -> CommandApp? {
        // Dictation can insert spaces at word boundaries in an app's filename.
        // Match the complete name. Never use substrings, window titles or a fuzzy score.
        let matches = apps.filter { app in
            let base = app.url.deletingPathExtension().lastPathComponent
            guard base == app.name, base.utf8.count <= 320 else { return false }
            if base.caseInsensitiveCompare(name) == .orderedSame { return true }
            guard name.contains(" ") else { return false }
            let spaced = base.replacingOccurrences(
                of: #"(?<=[a-z0-9])(?=[A-Z])"#, with: " ", options: .regularExpression)
            return spaced.caseInsensitiveCompare(name) == .orderedSame
        }
        guard let app = matches.first else { return nil }
        guard matches.count == 1, let pid = app.pid, pid > 0, app.url.isFileURL,
            app.url.pathExtension == "app", app.bundle != Brand.bundleIdentifier,
            app.bundle.wholeMatch(of: /[A-Za-z0-9._-]{1,255}/) != nil,
            apps.filter({ $0.bundle.caseInsensitiveCompare(app.bundle) == .orderedSame }).count == 1
        else { throw changed }
        return app
    }
}

@MainActor extension Studio {
    func validateOpenApp(_ route: ResolvedCommand?) throws {
        guard let route, let choice = route.openApp else { return }
        try checkAutomaticAccess(to: choice.app)
        guard let pid = choice.app.pid, let native = route.native,
            let window = native.window, window.belongs(to: pid), window.boundToDocument,
            native.bundle == choice.app.bundle,
            native.application == choice.app.url.standardizedFileURL.resolvingSymlinksInPath(),
            !route.launchIfNeeded, !route.openOnly, route.mode == .background,
            route.target == "native:" + choice.app.bundle,
            try environment.runningMatch(choice.requested) == choice.app
        else { throw RunningAppChoice.changed }
    }

    /// The requested destination is a preview, not a resolved identity. This
    /// label never reads a window or looks up applications, URLs or accounts.
    private var requestedDestination: String? {
        guard !draft.isEmpty, draft.utf8.count <= 4096,
            let intent = try? CommandIntent.parse(live.active ? LiveRequest.normalized(draft) : draft)
        else { return nil }
        switch intent {
        case .application(let name, let body) where body != nil:
            return name
        case .website(let url, _):
            return URLComponents(string: url)?.host
        default: return nil
        }
    }

    /// Local metadata only. No window title, screen pixels or switch history.
    package var automaticAppHint: String? {
        guard commandBarVisible, target == "automatic", followup == nil,
            readyWorkspace == nil, !live.appWindow.engaged,
            !emergency, !damagedPreferences, mode != .autonomous
        else { return nil }
        if let route = pendingRemote?.route { return "Review · " + route.title }
        if let name = requestedDestination { return "Requested · " + name }
        _ = foregroundRevision
        guard let app = try? environment.foreground() else { return "No front app" }
        do { try checkAutomaticAccess(to: app) } catch {
            return CommandApp.requiresExplicitSelection(app.bundle)
                ? "Terminal blocked" : "Protected app"
        }
        let label = app.name.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }
        return "Front · " + String(String(label).prefix(64))
    }

    var targetReviewTitle: String {
        pendingRemote?.route?.openApp == nil
            ? "Send this task to a remote model?" : "Use this open app?"
    }

    var targetReviewMessage: String {
        var text = destinationConsent
        if let app = pendingRemote?.route?.openApp?.app {
            text +=
                "\(app.name) (\(app.bundle)) is already running. Confirm this copy for this task. Orbit won’t launch a replacement.\n\n"
        }
        if remoteRecipients.isEmpty {
            return text + "This task uses a local provider."
        }
        text +=
            "The instruction, filtered observations and task history for \(remoteTarget) will go to \(remoteRecipients.joined(separator: " and ")). "
        text += remoteImages ? "Sanitised images are enabled. " : "Images are off. "
        return text + "Provider charges may apply."
    }
}
