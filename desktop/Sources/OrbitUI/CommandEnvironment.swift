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
    var foreground: () throws -> CommandApp
    var installed: (String) async throws -> CommandApp
    var focusedWindow: (NativeTarget, pid_t) async throws -> WindowChoice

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
                        "Bring the app forward and use the command shortcut, or name a website.")
                }
                return CommandApp(
                    name: process.localizedName ?? url.deletingPathExtension().lastPathComponent,
                    bundle: bundle, url: url, pid: process.processIdentifier)
            },
            installed: { name in
                // Never run a path, URL scheme, executable or a fuzzy match from speech.
                let url = try await Task.detached { try installedURL(named: name) }.value
                return try app(at: url)
            }, focusedWindow: { target, pid in try await target.focusedWindow(pid: pid) })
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
        guard matches.count == 1, let result = matches.first else {
            throw UserIssue(
                "Name one installed application exactly, or choose the application from the target menu."
            )
        }
        return result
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
