import AppKit
import OrbitAccessibility
import OrbitCore

/// A single application identity. No window name, accessibility text or pixels.
struct CommandApp: Equatable, Sendable {
    let name: String
    let bundle: String
    let url: URL
    let pid: pid_t?
}

@MainActor struct CommandEnvironment {
    /// A definite miss is different from an ambiguous, restricted or
    /// otherwise unresolvable app. Only definite misses may be ordinary nouns.
    struct MissingApplication: LocalizedError {
        var errorDescription: String? {
            "Name one installed application exactly, or choose the application from the target menu."
        }
    }
    var foreground: () throws -> CommandApp
    var installed: (String) async throws -> CommandApp
    var focusedWindow: (NativeTarget, pid_t) async throws -> WindowChoice
    var backgroundWindow: ((NativeTarget, pid_t) async throws -> WindowChoice)?
    var runningMatch: (String) throws -> CommandApp? = { _ in nil }
    var bindDocument: (WindowChoice) async throws -> WindowChoice = { try await $0.bindingDocument() }
    var runningPreview: (app: CommandApp, message: String)?

    nonisolated static let mailURL = URL(fileURLWithPath: "/System/Applications/Mail.app")

    func named(_ name: String) async throws -> CommandApp {
        let mail = CommandIntent.isMailAlias(name)
        let app = try await installed(mail ? "Mail" : name)
        guard !mail || (app.url.path == Self.mailURL.path && app.bundle == "com.apple.mail") else {
            throw UserIssue("Apple Mail is unavailable. Name the exact installed app instead.")
        }
        return app
    }

    static var unavailable: Self {
        let error = UserIssue("Desktop context is unavailable in the test environment.")
        return Self(
            foreground: { throw error }, installed: { _ in throw error },
            focusedWindow: { _, _ in throw error })
    }

    static var live: Self {
        Self(
            foreground: {
                guard let process = NSWorkspace.shared.frontmostApplication,
                    !process.isTerminated, process.activationPolicy == .regular,
                    let url = process.bundleURL, let bundle = process.bundleIdentifier,
                    bundle != Brand.bundleIdentifier
                else {
                    throw UserIssue(
                        "Name an app or website, or use the command shortcut over the intended window.")
                }
                return CommandApp(
                    name: process.localizedName ?? url.deletingPathExtension().lastPathComponent,
                    bundle: bundle, url: url, pid: process.processIdentifier)
            },
            installed: { name in
                // Never run a path, URL scheme, executable or a fuzzy match from speech.
                let url = try await Task.detached { try installedURL(named: name) }.value
                return try app(at: url)
            }, focusedWindow: { target, pid in try await target.focusedWindow(pid: pid) },
            backgroundWindow: { target, pid in
                try await target.focusedWindow(pid: pid, allowSingleInactive: true)
            },
            runningMatch: { name in
                let apps = NSWorkspace.shared.runningApplications.compactMap { app -> CommandApp? in
                    guard !app.isTerminated, app.activationPolicy == .regular,
                        let url = app.bundleURL, url.isFileURL, url.pathExtension == "app",
                        let bundle = app.bundleIdentifier
                    else { return nil }
                    return CommandApp(
                        name: url.deletingPathExtension().lastPathComponent, bundle: bundle,
                        url: url, pid: app.processIdentifier)
                }
                guard let match = try RunningAppChoice.unique(name, among: apps) else { return nil }
                guard try app(at: match.url) == match else { throw RunningAppChoice.changed }
                return match
            })
    }

    static func app(at url: URL) throws -> CommandApp {
        guard let bundle = Bundle(url: url)?.bundleIdentifier, !bundle.isEmpty,
            bundle != Brand.bundleIdentifier
        else { throw UserIssue("Choose an installed application other than Orbit.") }
        let processes = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
            .filter { !$0.isTerminated }
        guard processes.count <= 1,
            processes.allSatisfy({ app in
                app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == url
                    && app.activationPolicy == .regular
            })
        else { throw UserIssue("The application name is ambiguous. Pick the exact app.") }
        return CommandApp(
            name: url.deletingPathExtension().lastPathComponent, bundle: bundle,
            url: url, pid: processes.first?.processIdentifier)
    }

    nonisolated private static func installedURL(named wanted: String) throws -> URL {
        if CommandIntent.isMailAlias(wanted) {
            let app = mailURL.standardizedFileURL.resolvingSymlinksInPath()
            guard app.path == mailURL.path, Bundle(url: app)?.bundleIdentifier == "com.apple.mail" else {
                throw UserIssue("Apple Mail is unavailable. Name the exact installed app instead.")
            }
            return app
        }
        let manager = FileManager.default
        let roots = [
            "/System/Applications", "/System/Applications/Utilities", "/Applications",
            "/Applications/Utilities",
            manager.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path,
        ]
        var matches = Set<URL>()
        if wanted.caseInsensitiveCompare("Finder") == .orderedSame {
            matches.insert(URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))
        }
        for path in roots {
            let root = URL(fileURLWithPath: path, isDirectory: true)
            let children = try? manager.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil,
                options: .skipsHiddenFiles)
            for url in children ?? []
            where url.pathExtension == "app"
                && url.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(wanted)
                    == .orderedSame
            {
                let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
                guard resolved.deletingLastPathComponent().path == root.resolvingSymlinksInPath().path
                else { continue }
                matches.insert(resolved)
            }
        }
        guard !matches.isEmpty else { throw MissingApplication() }
        guard matches.count == 1, let result = matches.first else {
            throw UserIssue(
                "Name one installed application exactly, or choose the application from the target menu."
            )
        }
        return result
    }
}

extension Studio {
    var canShowRunningApplication: Bool {
        guard !isTesting, !emergency, let info = environment.runningPreview else { return false }
        return routePreview == info.message && !preferences.excludedApps.contains(info.app.bundle)
    }

    func showRunningApplication() {
        guard canShowRunningApplication, let app = environment.runningPreview?.app else { return }
        showRunningApplication(app)
    }

    /// Only an explicit user click may activate an existing process. Never
    /// launch a replacement after a PID, bundle or application path changes.
    func showRunningApplication(_ app: CommandApp) {
        guard !isTesting, canDispatch, !preferences.excludedApps.contains(app.bundle),
            let pid = app.pid, let current = try? CommandEnvironment.app(at: app.url), current == app,
            let process = NSRunningApplication(processIdentifier: pid),
            process.bundleIdentifier == app.bundle, !process.isTerminated,
            process.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == app.url,
            process.activate(options: [])
        else {
            notify("Couldn’t show the original app. Check that it is still open and permitted.")
            return
        }
        routePreview = nil
    }
}

#if DEBUG
    extension Studio {
        /// Only the fixture in this checkout is installed for this harness.
        /// No foreground lookup or system-wide app discovery is available.
        public func useFixtureCommands() throws {
            let fixture = config.projectRoot.appendingPathComponent("build/OrbitFixture.app")
                .standardizedFileURL.resolvingSymlinksInPath()
            guard isTesting, !config.bundled,
                Bundle(url: fixture)?.bundleIdentifier == "org.orbit.fixture"
            else { throw UserIssue("The fixture is unavailable.") }
            environment = .unavailable
            environment.installed = { name in
                guard name == "OrbitFixture",
                    Bundle(url: fixture)?.bundleIdentifier == "org.orbit.fixture"
                else { throw UserIssue("Unexpected fixture name.") }
                return try CommandEnvironment.app(at: fixture)
            }
            environment.focusedWindow = { target, pid in
                guard target.application == fixture, target.bundle == "org.orbit.fixture"
                else { throw UserIssue("Unexpected fixture window.") }
                return try await target.focusedWindow(pid: pid)
            }
            preferences.onboarded = true
            target = "automatic"
            mode = .background
        }
    }
#endif
