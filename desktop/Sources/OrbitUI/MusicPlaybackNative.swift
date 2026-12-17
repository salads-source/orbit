import AppKit
import ApplicationServices
import OrbitCore
import Security

/// Pin both the installed code and the running process. Never use a window
/// title, the default URL handler or the frontmost application as authority.
struct MusicIdentity: Sendable {
    let service: MusicService
    let url: URL
    let pid: pid_t

    static var unavailable: UserIssue {
        UserIssue("Can’t verify the installed music app. Check its installation and try again.")
    }

    static func requirement(_ service: MusicService) throws -> SecRequirement {
        // Designated signing identities, independent of the app's path.
        let expression =
            service == .spotify
            ? #"identifier "com.spotify.client" and anchor apple generic and certificate leaf[subject.OU] = "2FNC3A47ZF""#
            : #"identifier "com.apple.Music" and anchor apple"#
        var result: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &result) == errSecSuccess,
            let result
        else { throw unavailable }
        return result
    }

    static func installed(_ app: CommandApp, _ service: MusicService) throws {
        var code: SecStaticCode?
        guard app.bundle == service.bundle, app.url.isFileURL,
            app.url == app.url.standardizedFileURL.resolvingSymlinksInPath(),
            SecStaticCodeCreateWithPath(app.url as CFURL, [], &code) == errSecSuccess, let code,
            SecStaticCodeCheckValidity(code, [], try requirement(service)) == errSecSuccess
        else { throw unavailable }
    }

    func validate() throws {
        try Task.checkCancellation()
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)]
        guard pid > 0,
            SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess,
            let code,
            SecCodeCheckValidity(code, [], try Self.requirement(service)) == errSecSuccess
        else { throw Self.unavailable }
    }

    @MainActor static func configuration() -> NSWorkspace.OpenConfiguration {
        let options = NSWorkspace.OpenConfiguration()
        options.activates = false
        options.addsToRecentItems = false
        options.createsNewApplicationInstance = false
        options.promptsUserIfNeeded = false
        return options
    }

    @MainActor func openSearch(_ request: MusicRequest, check: MusicCheck) async throws {
        guard service == .spotify, let destination = request.spotifySearch,
            try CommandEnvironment.app(at: url).pid == pid
        else { throw Self.unavailable }
        try validate()
        try check()
        let opened = try await NSWorkspace.shared.open(
            [destination], withApplicationAt: url, configuration: Self.configuration())
        guard opened.processIdentifier == pid, opened.bundleIdentifier == service.bundle else {
            throw Self.unavailable
        }
    }
}

actor MusicPlaybackNative: MusicPlayer {
    let identity: MusicIdentity
    private let events: MusicEvents
    private var proposed: MusicTrack?

    private init(_ identity: MusicIdentity) {
        self.identity = identity
        self.events = MusicEvents(identity)
    }

    @MainActor static func connect(
        _ app: CommandApp, _ service: MusicService, _ check: MusicCheck
    ) async throws -> any MusicPlayer {
        guard service != .spotify || AXIsProcessTrusted() else {
            throw UserIssue(
                "Allow Orbit in Privacy & Security → Accessibility to read Spotify search results.")
        }
        try await Task.detached { try MusicIdentity.installed(app, service) }.value
        try check()
        guard try CommandEnvironment.app(at: app.url) == app else { throw MusicIdentity.unavailable }
        if app.pid == nil {
            try check()
            _ = try await NSWorkspace.shared.openApplication(
                at: app.url, configuration: MusicIdentity.configuration())
        }
        try check()
        let running = try CommandEnvironment.app(at: app.url)
        guard running.bundle == service.bundle, let pid = running.pid, app.pid == nil || app.pid == pid
        else { throw MusicIdentity.unavailable }
        return MusicPlaybackNative(MusicIdentity(service: service, url: app.url, pid: pid))
    }

    func search(_ request: MusicRequest, check: MusicCheck) async throws -> [MusicTrack] {
        guard request.service == identity.service else { throw MusicIdentity.unavailable }
        try await check()
        try identity.validate()
        // Resolve macOS Automation consent before sending the user's query.
        try events.authorize()
        try await check()
        let results: [MusicTrack]
        if request.service == .spotify {
            try await identity.openSearch(request, check: check)
            results = try await spotifyMatches(request, check: check)
        } else {
            results = try events.libraryMatches(request)
        }
        proposed = try request.exact(results)
        return results
    }

    func play(_ track: MusicTrack, check: MusicCheck) async throws {
        guard track == proposed else { throw MusicIdentity.unavailable }
        proposed = nil
        try await check()
        try identity.validate()
        if identity.service == .spotify {
            let request = MusicRequest(service: .spotify, title: track.title, artist: track.artist)
            guard let results = try SpotifySurface.read(request, pid: identity.pid),
                try request.exact(results).id == track.id
            else {
                throw UserIssue("Spotify’s search changed. No playback request was sent.")
            }
        } else {
            try events.verifyLibraryReference(track)
        }
        try await check()
        try events.play(track)
    }

    func playing() throws -> MusicTrack? {
        try identity.validate()
        return try events.playing()
    }

    private func spotifyMatches(_ request: MusicRequest, check: MusicCheck) async throws -> [MusicTrack]
    {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        var previous: MusicTrack?
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(220))
            try await check()
            try identity.validate()
            guard let results = try SpotifySurface.read(request, pid: identity.pid),
                results.contains(where: request.matches)
            else {
                previous = nil
                continue
            }
            let match = try request.exact(results)
            if match == previous { return results }
            previous = match
        }
        throw UserIssue(
            "Spotify didn’t expose one matching song and artist. Check its search results and sign-in status."
        )
    }
}
