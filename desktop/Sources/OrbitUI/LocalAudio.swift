import AVFoundation
import AppKit
import Observation
import OrbitCore
import UniformTypeIdentifiers

/// A single file grant belongs to this Live session. Playing, pausing and
/// resuming never open another app, inspect a user library or invoke a model.
@MainActor @Observable final class LocalAudio {
    private struct Turn {
        let id = UUID()
        let request: LocalAudioRequest
        let scope: CommandScope
        let deadline: ContinuousClock.Instant
    }

    private struct Playback {
        let id: UUID
        let session: UUID?
        let command: UUID
        let generation: UUID
        let authority: ContinuationAuthority
        let deadline: ContinuousClock.Instant
        let file: LocalAudioFile
        let source: LocalAudioBytes
        let player: AVPlayer
    }

    private var pending: Turn?
    private var playback: Playback?
    private(set) var search: LocalAudioSearch?
    private(set) var name: String?
    private(set) var message: String?
    private(set) var busy = false
    private(set) var isPlaying = false
    private(set) var isPaused = false
    private(set) var currentSeconds: Double = 0
    private(set) var duration: Double = 0
    var isMuted: Bool { playback?.player.isMuted == true && playback?.player.volume == 0 }
    var showing: Bool { needsReview || playback != nil || message != nil }
    var needsReview: Bool { pending != nil || busy }

    @ObservationIgnored private var picker: NSOpenPanel?
    @ObservationIgnored private weak var owner: Studio?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var onAdvance: LiveActivity.Outcome?
    @ObservationIgnored private var opening: Task<Void, Never>?

    static func recognizes(_ text: String) -> Bool { (try? LocalAudioRequest.parse(text)) != nil }

    func cancel() {
        if let owner, pending?.scope.draft == owner.draft { owner.draft = "" }
        expiry?.cancel()
        expiry = nil
        monitor?.cancel()
        monitor = nil
        opening?.cancel()
        opening = nil
        pending = nil
        picker?.cancel(nil)
        picker = nil
        playback?.player.pause()
        playback?.player.replaceCurrentItem(with: nil)
        if let playback { owner?.live.record(.audioReleased, session: playback.session) }
        onAdvance = nil
        owner = nil
        playback = nil
        search = nil
        busy = false
        isPlaying = false
        isPaused = false
        currentSeconds = 0
        duration = 0
        name = nil
        message = nil
    }

    private func authorize(_ studio: Studio) throws {
        try Task.checkCancellation()
        let masks = studio.preferences.masks["files"]
        guard studio.live.active, studio.target == "automatic", studio.mode == .background,
            studio.connection == .online, !studio.snapshot.stopped, !studio.emergency,
            !studio.damagedPreferences, !studio.preferences.readOnly,
            !(masks?.enabled == true && (masks?.count ?? 0) > 0),
            !studio.credentials.changing, !studio.cloudVoice.enabled, !studio.appleSpeechNetwork
        else { throw UserIssue("Check Live, file privacy and writable access before playback.") }
    }

    private func check(_ turn: Turn, _ studio: Studio) throws {
        try authorize(studio)
        guard pending?.id == turn.id, .now < turn.deadline,
            turn.scope == CommandScope(studio, route: turn.scope.route),
            !studio.liveFiles.needsReview, !studio.documents.needsReview, !studio.music.needsReview,
            studio.live.choices.isEmpty, studio.verifyText.isEmpty, studio.pendingRemote == nil,
            !studio.confirmRemote, studio.inquiry == nil, studio.followup == nil,
            studio.orderedRun == nil, studio.arrows.turn == nil,
            !studio.snapshot.tasks.contains(where: { $0.canContinue && $0.confirmation != nil })
        else { throw UserIssue("The audio request changed. Choose the file again.") }
    }

    private func verify(_ session: Playback, _ studio: Studio) throws {
        try authorize(studio)
        let scope = CommandScope(studio)
        guard playback?.id == session.id, scope.liveID == session.session,
            scope.session == session.command, scope.generation == session.generation,
            session.authority == ContinuationAuthority(scope), session.deadline > .now,
            !studio.isTesting || isMuted
        else { throw UserIssue("Playback access expired. Choose the file again.") }
    }

    private func protect(_ text: String, turn: Turn, studio: Studio) async throws {
        let result = try await studio.protectText(text)
        try check(turn, studio)
        guard result.labels == ["PUBLIC"], result.text == text else {
            throw UserIssue("This audio name was withheld by file privacy settings.")
        }
    }

    func handle(_ text: String, studio: Studio) async throws -> Bool {
        guard let request = try LocalAudioRequest.parse(text) else { return false }
        switch request {
        case .play(let requested):
            guard !needsReview, playback == nil else {
                throw UserIssue("Stop the current audio or cancel its review first.")
            }
            let route = ResolvedCommand(
                target: "files", title: "Local audio", mode: .background, goal: "Play selected audio")
            let turn = Turn(
                request: request, scope: CommandScope(studio, route: route),
                deadline: SequenceBudget(studio.preferences).deadline)
            pending = turn
            owner = studio
            busy = true
            message = nil
            do {
                try check(turn, studio)
                if let requested { try await protect(requested, turn: turn, studio: studio) }
                name = requested
                busy = false
                expire(turn)
            } catch {
                if pending?.id == turn.id { cancel() }
                throw error
            }
        case .stop:
            cancel()
            studio.draft = ""
        case .pause:
            try pause(in: studio)
            studio.draft = ""
        case .resume:
            try await resume(in: studio)
            studio.draft = ""
        }
        return true
    }

    private func expire(_ turn: Turn) {
        let until = min(turn.deadline, .now.advanced(by: .seconds(90)))
        let id = turn.id
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
            guard let self, self.pending?.id == id else { return }
            self.cancel()
            self.message = "The audio request expired. Choose a file again."
        }
    }

    func choose(_ studio: Studio, folder: Bool = false) {
        guard !studio.isTesting, !busy, picker == nil, let turn = pending else { return }
        let panel = NSOpenPanel()
        panel.prompt = folder ? "Search this folder" : "Play in Orbit"
        if folder {
            panel.message = "Find audio names here and in subfolders. Choose one recording to play next."
        } else {
            panel.message = "Allow playback of this file until you stop, end Live or the grant expires."
            panel.allowedContentTypes = LocalAudioRequest.formats.compactMap {
                UTType(filenameExtension: $0)
            }
        }
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = !folder
        panel.canChooseDirectories = folder
        panel.resolvesAliases = false
        picker = panel
        panel.begin { [weak self, weak studio] response in
            guard let self, let studio, self.picker === panel, self.pending?.id == turn.id else {
                return
            }
            self.picker = nil
            guard response == .OK, let url = panel.url else { return }
            self.open(studio) { audio, studio in
                if folder {
                    try await audio.selectFolder(url, studio: studio)
                } else {
                    try await audio.selectFile(url, studio: studio)
                }
            }
        }
    }

    func open(_ studio: Studio, action: @escaping @MainActor (LocalAudio, Studio) async throws -> Void) {
        guard !busy, opening == nil, let id = pending?.id else { return }
        opening = Task { [weak self, weak studio] in
            guard let self, let studio, self.pending?.id == id else { return }
            defer { if self.pending?.id == id { self.opening = nil } }
            do { try await action(self, studio) } catch {
                if !Task.isCancelled { studio.report(error) }
            }
        }
    }

    func selectFolder(_ root: URL, studio: Studio) async throws {
        guard let turn = pending, !busy, picker == nil else { throw LocalAudioFile.invalid }
        busy = true
        search = nil
        do {
            try check(turn, studio)
            try await protect(root.path, turn: turn, studio: studio)
            let result = try await LocalAudioSearch.find(root, request: turn.request, studio: studio) {
                try check(turn, studio)
            }
            try check(turn, studio)
            search = result
            busy = false
        } catch {
            if pending?.id == turn.id { opening = nil; cancel() }
            throw error
        }
    }

    func select(_ option: LocalAudioSearch.Option, in studio: Studio) async throws {
        guard let search, search.options.contains(option) else { throw DocumentFolder.stale }
        let url = search.folder.url.appending(path: option.file.relative, directoryHint: .notDirectory)
        try await start(url, selected: option, studio: studio)
    }

    func selectFile(_ url: URL, studio: Studio) async throws {
        try await start(url, selected: nil, studio: studio)
    }

    private func start(_ url: URL, selected: LocalAudioSearch.Option?, studio: Studio) async throws {
        guard let turn = pending, !busy, picker == nil else { throw LocalAudioFile.invalid }
        busy = true
        do {
            try check(turn, studio)
            guard turn.request.matches(url) else {
                throw UserIssue("Choose the named audio file or request another title.")
            }
            if let selected {
                guard let search else { throw DocumentFolder.stale }
                try await search.verify(selected, in: studio)
                try check(turn, studio)
            }
            let file = try await Task.detached { try LocalAudioFile(url) }.value
            try check(turn, studio)
            if let selected {
                guard let search else { throw DocumentFolder.stale }
                try await search.verify(selected, in: studio)
                try check(turn, studio)
            }
            try await protect(url.lastPathComponent, turn: turn, studio: studio)
            try await protect(url.path, turn: turn, studio: studio)
            let bytes = try await Task.detached { try file.read() }.value
            try check(turn, studio)
            let item = AVPlayerItem(asset: bytes.asset())
            let player = AVPlayer()
            player.allowsExternalPlayback = false
            if studio.isTesting {
                player.volume = 0
                player.isMuted = true
            }
            player.replaceCurrentItem(with: item)
            let until = ContinuousClock.now.advanced(by: .seconds(8))
            while item.status == .unknown, ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(35))
                try check(turn, studio)
            }
            guard item.status == .readyToPlay, item.duration.seconds.isFinite, item.duration.seconds > 0
            else { throw LocalAudioFile.invalid }
            try await Task.detached { try file.validate() }.value
            try check(turn, studio)
            let session = Playback(
                id: turn.id, session: turn.scope.liveID, command: turn.scope.session,
                generation: turn.scope.generation, authority: ContinuationAuthority(turn.scope),
                deadline: turn.deadline, file: file, source: bytes, player: player)
            playback = session
            try verify(session, studio)
            duration = item.duration.seconds
            name = file.url.lastPathComponent
            search = nil
            pending = nil
            expiry?.cancel()
            expiry = nil
            opening = nil
            busy = false
            studio.draft = ""
            isPlaying = true
            onAdvance = .audioStarted
            player.play()
            monitor(session, studio)
        } catch {
            if pending?.id == turn.id { opening = nil; cancel() }
            throw error
        }
    }

    private func monitor(_ session: Playback, _ studio: Studio) {
        monitor = Task { [weak self, weak studio] in
            do {
                var lastProgress = ContinuousClock.now
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(200))
                    guard let self, let studio, self.playback?.id == session.id else {
                        session.player.pause()
                        return
                    }
                    try self.verify(session, studio)
                    let seconds = session.player.currentTime().seconds
                    guard seconds.isFinite, session.player.currentItem?.status == .readyToPlay else {
                        throw LocalAudioFile.invalid
                    }
                    if self.isPaused || seconds > self.currentSeconds {
                        lastProgress = .now
                    } else if lastProgress.duration(to: .now) > .seconds(4) {
                        throw LocalAudioFile.invalid
                    }
                    // play() is a request. A moving player clock supplies the receipt.
                    if let event = self.onAdvance, self.isPlaying, seconds > self.currentSeconds {
                        self.onAdvance = nil
                        studio.live.record(event, session: session.session)
                    }
                    self.currentSeconds = min(self.duration, max(0, seconds))
                    if self.isPlaying && session.player.rate == 0 && seconds >= self.duration - 0.04 {
                        self.cancel()
                        self.message = "Playback finished."
                        return
                    }
                    try await Task.detached { try session.file.validate() }.value
                }
            } catch {
                guard let self, self.playback?.id == session.id else { return }
                self.cancel()
                self.message = "Playback stopped. Check the file and permissions."
            }
        }
    }

    func pause(in studio: Studio) throws {
        guard let playback, isPlaying else { throw UserIssue("No local audio is playing.") }
        playback.player.pause()
        isPaused = true
        isPlaying = false
        currentSeconds = playback.player.currentTime().seconds
        do { try verify(playback, studio) } catch { cancel(); throw error }
        onAdvance = nil
        if playback.player.rate == 0 { studio.live.record(.audioPaused, session: playback.session) }
    }

    func resume(in studio: Studio) async throws {
        guard let session = playback, isPaused else { throw UserIssue("No local audio is paused.") }
        let scope = CommandScope(studio)
        do {
            try verify(session, studio)
            try await Task.detached { try session.file.validate() }.value
            try verify(session, studio)
            guard scope == CommandScope(studio), isPaused else { throw CancellationError() }
            isPaused = false
            isPlaying = true
            onAdvance = .audioResumed
            session.player.play()
        } catch {
            if playback?.id == session.id { cancel() }
            throw error
        }
    }
}
