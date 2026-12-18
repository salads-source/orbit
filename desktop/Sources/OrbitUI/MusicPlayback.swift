import Foundation
import Observation
import OrbitCore

typealias MusicCheck = @MainActor @Sendable () throws -> Void

protocol MusicPlayer: Actor {
    func search(_ request: MusicRequest, check: MusicCheck) async throws -> [MusicTrack]
    func play(_ track: MusicTrack, check: MusicCheck) async throws
    func playing() throws -> MusicTrack?
}

/// Live-only playback. The selected app receives the user's search, never a
/// model's proposed text. A playback request is issued at most once.
@MainActor @Observable final class MusicPlayback {
    typealias Connect = @MainActor (CommandApp, MusicService, MusicCheck) async throws -> any MusicPlayer
    typealias Filter = @MainActor (Studio, String) async throws -> ProtectedText

    private struct Permit {
        let service: MusicService
        let location: URL
        let session: UUID
        let authority: ContinuationAuthority
        let until: ContinuousClock.Instant

        func covers(_ pending: Pending) -> Bool {
            service == pending.prompt.service && location == pending.app.url
                && session == pending.session && authority == ContinuationAuthority(pending.scope)
                && until > .now
        }
    }

    private struct Pending {
        let id = UUID()
        let prompt: MusicPrompt
        let app: CommandApp
        let session: UUID
        let scope: CommandScope
        let until: ContinuousClock.Instant
    }

    /// Spotify's local dictionary reports playback, but not the Connect
    /// speaker. A first search must never double as an output confirmation.
    struct OutputReview: Identifiable {
        let id: UUID
        let artists: String
        let release: MusicTrack.Release?
    }
    private(set) var outputReview: OutputReview?
    @ObservationIgnored private var answer: CheckedContinuation<Bool, Never>?

    private var pending: Pending?
    var searchReviewID: UUID? { !busy && request != nil ? pending?.id : nil }
    private var permission: Permit?
    private(set) var request: MusicRequest?
    private(set) var busy = false
    private(set) var verified = false
    private(set) var message = ""
    var visible: Bool { pending != nil || request != nil }
    var needsReview: Bool { pending != nil }
    var needsArtist: Bool { pending != nil && request == nil }
    var askingAbout: MusicPrompt? { needsArtist ? pending?.prompt : nil }
    private(set) var artistPromptID: UUID?
    var artistDraft = ""
    var canRevoke: Bool { permission != nil }
    var remember = false
    @ObservationIgnored private let connect: Connect?
    @ObservationIgnored private let filter: Filter
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var permissionExpiry: Task<Void, Never>?
    /// One optional search, with independent playback review. Never persisted.
    private struct SearchGrant {
        let session: UUID
        let authority: ContinuationAuthority
        let patterns: String
        let until: ContinuousClock.Instant
    }
    private var searchGrant: SearchGrant?

    func allowNextSpotifySearch(in studio: Studio) {
        guard let session = studio.live.id, !needsReview, !studio.preferences.readOnly,
            !studio.preferences.excludedApps.contains(MusicService.spotify.bundle)
        else { return }
        let minutes = max(1, min(10, studio.preferences.ttlMinutes))
        searchGrant = SearchGrant(
            session: session, authority: ContinuationAuthority(CommandScope(studio)),
            patterns: studio.customPatterns, until: .now.advanced(by: .seconds(60 * minutes)))
    }

    init(
        filter: @escaping Filter = { try await $0.protectText($1) },
        connect: Connect? = nil
    ) {
        self.filter = filter
        self.connect = connect
    }

    private func authorize(_ request: MusicPrompt, in studio: Studio) throws {
        try Task.checkCancellation()
        guard studio.live.active, studio.mode == .background, studio.target == "automatic",
            studio.connection == .online, !studio.snapshot.stopped, !studio.emergency,
            !studio.damagedPreferences, studio.followup == nil,
            studio.orderedRun == nil, studio.inquiry == nil, studio.pendingRemote == nil,
            !studio.confirmRemote, !studio.pickingDisplays, studio.verifyText.isEmpty,
            !studio.credentials.changing, studio.fileVoice == nil, !studio.cloudVoice.enabled,
            !studio.appleSpeechNetwork,
            !studio.snapshot.tasks.contains(where: {
                $0.canContinue && $0.confirmation != nil
            })
        else { throw UserIssue("Finish the current review and start a new Live music request.") }
        let bundle = request.service.bundle
        guard !studio.preferences.readOnly, !studio.preferences.excludedApps.contains(bundle),
            !studio.preferences.masks.contains(where: { key, mask in
                mask.enabled && mask.count > 0
                    && (key == "native:" + bundle || key.hasPrefix("display:"))
            })
        else {
            throw UserIssue("Read-only access, app exclusions or a privacy mask prevent music control.")
        }
        guard !studio.active.contains(where: { $0.target == "native:" + bundle }) else {
            throw UserIssue("Another task is using this music app. Finish it first.")
        }
    }

    func handle(_ text: String, studio: Studio) async throws -> Bool {
        guard let choice = try MusicPrompt.parse(text) else { return false }
        guard !needsReview, let session = studio.live.id else {
            throw UserIssue("Start Live and finish any pending music request first.")
        }
        try authorize(choice, in: studio)
        let issued = generation
        let original = CommandScope(studio)
        let app = try await studio.environment.named(choice.service.application)
        guard issued == generation, original == CommandScope(studio), studio.live.id == session,
            !needsReview
        else {
            throw CancellationError()
        }
        try authorize(choice, in: studio)
        guard app.bundle == choice.service.bundle else {
            throw UserIssue("The selected music app is unavailable. Check its installation.")
        }
        studio.draft = ""
        artistPromptID = choice.artist == nil ? UUID() : nil
        let next = Pending(
            prompt: choice, app: app, session: session, scope: CommandScope(studio),
            until: .now.advanced(by: .seconds(90)))
        pending = next
        request = choice.request
        artistDraft = ""
        verified = false
        remember = false
        message = ""
        expiry = Task { [weak self, weak studio] in
            try? await Task.sleep(until: next.until, clock: .continuous)
            if !Task.isCancelled, let self, self.pending?.id == next.id {
                if self.needsArtist {
                    studio?.notify("The artist prompt expired. Request the song again.")
                }
                self.finish("The request expired. Check the player before requesting another song.")
            }
        }
        let grant = searchGrant
        searchGrant = nil
        if permission?.covers(next) == true {
            approve(in: studio)
        } else {
            revoke()
            if choice.service == .spotify, choice.request != nil, let grant,
                grant.session == session, grant.authority == ContinuationAuthority(next.scope),
                grant.patterns == studio.customPatterns, grant.until > .now
            {
                approve(in: studio)
            }
        }
        return true
    }

    /// Accept only the missing artist. No other part of the reviewed request
    /// can be edited or supplied by a new foreground window or a late phrase.
    func specifyArtist(_ artist: String, studio: Studio) async throws {
        guard needsArtist, let next = pending else {
            throw UserIssue("The song request ended. Name the song and artist again.")
        }
        let name = try MusicPrompt.artistName(artist)
        if !artistDraft.isEmpty, !MusicRequest.same(name, try MusicPrompt.artistName(artistDraft)) {
            throw UserIssue("Finish or clear the artist you’ve started typing.")
        }
        guard studio.draft.isEmpty else { throw UserIssue("Finish or clear the other command first.") }
        do { try check(next, studio: studio) } catch {
            finish("The command or permission changed.")
            throw error
        }
        request = MusicRequest(service: next.prompt.service, title: next.prompt.title, artist: name)
        artistPromptID = nil
        artistDraft = ""
        if permission?.covers(next) == true { approve(in: studio) }
    }

    private func check(_ next: Pending, studio: Studio) throws {
        let current = CommandScope(studio)
        guard pending?.id == next.id, studio.live.id == next.session else {
            throw UserIssue("The Live session or request changed. Start a new request.")
        }
        guard next.until > .now, permission?.covers(next) != false else {
            throw UserIssue("The review or permission expired. Start a new request.")
        }
        try authorize(next.prompt, in: studio)
        // Returning to the review panel itself can change frontmost app.
        // A complete request fixes the player, its installation and the
        // query before either review. Never relax an unfinished prompt.
        if next.scope == current { return }
        if next.prompt.service == .spotify, let request, request.service == .spotify,
            next.scope.matchesPlayerReview(current)
        {
            return
        }
        if next.scope.draft != current.draft || next.scope.check != current.check {
            throw UserIssue("The command was edited. Review the new text before trying again.")
        }
        if next.scope.settings != current.settings || next.scope.revision != current.revision
            || next.scope.patterns != current.patterns
        {
            throw UserIssue("Settings or privacy rules changed. Start a new request.")
        }
        throw UserIssue("The active task or command context changed. Start a new request.")
    }

    /// Check the exact fields and wire query. A protected value can straddle
    /// the title and artist, including when supplied in separate voice turns.
    /// A playback grant never exempts later searches from local filtering.
    private func checkPrivacy(_ choice: MusicRequest, in studio: Studio, check: MusicCheck) async throws
    {
        for value in [choice.title, choice.artist, choice.query] {
            let result: ProtectedText
            do {
                result = try await filter(studio, value)
            } catch {
                throw UserIssue("Couldn't check song privacy. No search was sent.")
            }
            try check()
            guard result.text == value, result.labels == ["PUBLIC"] else {
                throw UserIssue("The song or artist was withheld by your privacy settings.")
            }
        }
    }

    func approveSearch(_ id: UUID, in studio: Studio, publicCatalog: Bool = false) {
        guard searchReviewID == id else { return }
        if publicCatalog {
            guard let request, let lookup = RecordingLookup(request, in: studio), !remember else {
                finish("The public lookup is no longer allowed. No search was sent.")
                return
            }
            approve(in: studio, catalog: lookup)
        } else {
            approve(in: studio)
        }
    }

    func approve(in studio: Studio, catalog: RecordingLookup? = nil) {
        guard !busy, let next = pending, let choice = request else { return }
        do { try check(next, studio: studio) } catch {
            finish((error as? UserIssue)?.errorDescription ?? "The review ended before search.")
            return
        }
        let reviewOutput =
            choice.service == .spotify && (catalog != nil || permission?.covers(next) != true)
        if remember {
            let seconds = 60 * max(1, min(10, studio.preferences.ttlMinutes))
            let until = ContinuousClock.now.advanced(by: .seconds(seconds))
            permission = Permit(
                service: choice.service, location: next.app.url, session: next.session,
                authority: ContinuationAuthority(next.scope), until: until)
            permissionExpiry = Task { [weak self] in
                try? await Task.sleep(until: until, clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                if self.busy {
                    self.finish("Music permission expired. Check your player.")
                } else {
                    self.revoke()
                }
            }
        }
        busy = true
        message = "Finding an exact match in \(choice.service.rawValue)…"
        job = Task { [weak self, weak studio] in
            guard let self, let studio else { return }
            let check: MusicCheck = { [weak self, weak studio] in
                guard let self, let studio else { throw CancellationError() }
                try self.check(next, studio: studio)
            }
            var requestedPlayback = false
            do {
                try check()
                try await self.checkPrivacy(choice, in: studio, check: check)
                try check()
                let player: any MusicPlayer
                if let connect {
                    player = try await connect(next.app, choice.service, check)
                } else {
                    guard !studio.isTesting else { throw CancellationError() }
                    player = try await MusicPlaybackNative.connect(
                        next.app, choice.service, check, catalog: catalog)
                }
                try check()
                let matches = try await player.search(choice, check: check)
                try check()
                let track = try choice.exact(matches)
                guard (catalog != nil) == (track.release != nil) else {
                    throw UserIssue("The recording source changed. No play command was sent.")
                }
                if reviewOutput {
                    let credits = track.creditedNames.joined(separator: ", ")
                    if !MusicRequest.same(credits, choice.artist) {
                        let protected = try await self.filter(studio, credits)
                        try check()
                        guard protected.text == credits, protected.labels == ["PUBLIC"] else {
                            throw UserIssue("The artist credits were withheld by your privacy settings.")
                        }
                    }
                    if let release = track.release {
                        let name = try await self.filter(studio, release.name)
                        try check()
                        guard name.text == release.name, name.labels == ["PUBLIC"],
                            track.title.count + credits.count + release.name.count <= 180
                        else { throw UserIssue("The full release couldn’t be shown safely.") }
                    }
                    let confirmed = await self.review(next.id, artists: credits, release: track.release)
                    guard confirmed else { return }
                    try check()
                    try await self.checkPrivacy(choice, in: studio, check: check)
                    try check()
                }
                self.message =
                    track.release == nil
                    ? "Checking playback…" : "Rechecking the release before playback…"
                // An external player can continue even if verification times
                // out. Retire the recognizer turn before handing over control.
                // The user can explicitly re-enable it after the handoff.
                if studio.listeningContinuously || studio.microphoneActive {
                    studio.cancelVoice()
                    studio.notify("Listening stopped for playback. Turn on the mic when ready.")
                }
                requestedPlayback = true
                try await player.play(track, check: check)
                for _ in 0..<18 {
                    try check()
                    let current = try await player.playing()
                    try check()
                    if let current, choice.confirmsPlayback(of: track, current: current) {
                        studio.live.record(
                            .player(choice.service, confirmed: true),
                            session: next.session, receipt: next.id)
                        self.finish(
                            "\(choice.service.rawValue) reports this track is playing.",
                            verified: true)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(180))
                }
                throw UserIssue("Playback couldn’t be verified. Check the player before trying again.")
            } catch {
                guard self.pending?.id == next.id else { return }
                if requestedPlayback, (try? check()) != nil {
                    studio.live.record(
                        .player(choice.service, confirmed: false),
                        session: next.session, receipt: next.id)
                }
                self.finish(
                    (error as? UserIssue)?.localizedDescription
                        ?? "Playback wasn’t confirmed. Check the player.")
            }
        }
    }

    private func review(_ id: UUID, artists: String, release: MusicTrack.Release?) async -> Bool {
        await withCheckedContinuation { continuation in
            answer = continuation
            outputReview = OutputReview(id: id, artists: artists, release: release)
        }
    }

    /// Only a click on this exact review may release the suspended operation.
    /// The native adapter re-reads the matching row before sending one event.
    func confirmOutput(_ id: UUID, in studio: Studio) {
        guard outputReview?.id == id, let next = pending, next.id == id, let answer else { return }
        do { try check(next, studio: studio) } catch {
            finish("The request changed. Check Spotify before trying again.")
            return
        }
        self.answer = nil
        outputReview = nil
        answer.resume(returning: true)
    }

    private func revoke() {
        permissionExpiry?.cancel()
        permissionExpiry = nil
        permission = nil
    }

    private func finish(_ text: String, verified: Bool = false) {
        job?.cancel()
        job = nil
        outputReview = nil
        answer?.resume(returning: false)
        answer = nil
        expiry?.cancel()
        expiry = nil
        pending = nil
        artistPromptID = nil
        artistDraft = ""
        busy = false
        remember = false
        self.verified = verified
        message = text
        if !verified { revoke() }
    }

    /// Cancel pending control. Never send an unsolicited pause to a player.
    func cancel() {
        generation = UUID()
        searchGrant = nil
        finish("")
        request = nil
    }
}
