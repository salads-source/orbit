import AppKit
import Observation
import OrbitAudio
import OrbitCore
import OrbitWhisper
import SwiftUI

/// Operator-run diagnostic. It has no access to the microphone or screen.
/// An argument can nominate test data, never an input, search or playback grant.
/// Only the ordinary Live review UI can authorize an external operation.
@MainActor @Observable public final class VoiceCheck: NSObject, NSWindowDelegate {
    private let studio: Studio
    private let folder: URL
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 620, height: 420),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let size = CGSize(width: 620, height: 420)
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var capture: Task<Void, Never>?
    @ObservationIgnored private var session: UUID?
    @ObservationIgnored private(set) var episode: MusicRequest?
    private(set) public var active = true
    private(set) var phrase = ""
    private(set) var heard = ""
    private(set) var status = "Checking the local voice setup"
    private(set) var recording = false
    private(set) var appOpened = false
    private(set) var coldStart = false
    private(set) var result = false
    private(set) var showReview = false
    private(set) var saved = false
    private(set) var failedCapture = false
    private var lastMark = ""

    public init?(studio: Studio, id: String) {
        guard let token = UUID(uuidString: id), token.uuidString == id else { return nil }
        let build = Bundle.main.bundleURL.deletingLastPathComponent()
        let folder = build.appending(
            path: "voice-check-" + token.uuidString, directoryHint: .isDirectory)
        var info = stat()
        guard build.lastPathComponent == "build", folder.resolvingSymlinksInPath().path == folder.path,
            lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
            !FileManager.default.fileExists(atPath: folder.appending(path: "result.mp4").path)
        else { return nil }
        self.studio = studio
        self.folder = folder
        super.init()
    }

    private func mark(_ name: String) {
        guard name != lastMark else { return }
        lastMark = name
        // No transcript, window text, track IDs or device metadata in the log.
        try? Data((name + "\n").utf8).write(to: folder.appending(path: "phase"), options: .atomic)
    }

    public func show() {
        window.title = "\(Brand.name) • Voice test"
        window.level = .floating
        window.delegate = self
        window.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: VoiceCheckView(check: self).environment(studio))
        content.sizingOptions = []
        window.contentView = content
        window.setContentSize(size)
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        job = Task { [weak self] in await self?.run(content) }
    }

    public func windowWillClose(_ notification: Notification) { stop() }

    public func stop() {
        if let session, session == studio.live.id { studio.live.stop(studio) }
        job?.cancel()
        capture?.cancel()
        active = false
    }

    func dismiss() { window.close() }

    private static func openPlayer() -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: MusicService.spotify.bundle)
            .contains { !$0.isTerminated }
    }

    static func validate(_ phrase: String, against expected: MusicRequest? = nil) throws -> MusicRequest
    {
        guard phrase.utf8.count <= 160, !phrase.contains("\n"),
            let candidate = try MusicRequest.parse(phrase), candidate.service == .spotify,
            expected.map({
                MusicRequest.same($0.title, candidate.title)
                    && MusicRequest.same($0.artist, candidate.artist)
                    && candidate.service == $0.service
            }) ?? true
        else { throw UserIssue("A single matching request is required.") }
        return candidate
    }

    private func readSample() throws -> String {
        let url = folder.appending(path: "sample.txt")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == geteuid(), info.st_nlink == 1, info.st_size > 0, info.st_size <= 160,
            let data = try file.read(upToCount: 161), data.count == info.st_size,
            let value = String(data: data, encoding: .utf8)
        else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    private func run(_ view: NSView) async {
        defer {
            capture?.cancel()
            if let session, session == studio.live.id { studio.live.stop(studio) }
            session = nil
            active = false
            recording = false
            showReview = false
            job = nil
        }
        do {
            mark("setup")
            let sample = try readSample()
            let expected = try Self.validate(sample)
            guard studio.canDispatch, !studio.live.active, studio.active.isEmpty,
                !studio.isTesting, studio.draft.isEmpty, !studio.preferences.readOnly,
                studio.preferences.onboarded, !studio.microphoneActive, !studio.snapshot.stopped
            else { throw UserIssue("Start with an idle, connected app.") }
            let checked = try await studio.protectText(sample)
            guard checked.text == sample, checked.labels == ["PUBLIC"], !Self.openPlayer() else {
                status = "The request is protected or the player is already open."
                mark("preflight-blocked")
                return
            }
            guard window.isVisible, !Task.isCancelled else { throw CancellationError() }
            coldStart = true
            phrase = sample
            let movie = try TrialMovie(url: folder.appending(path: "result.mp4"), size: size)
            defer { movie.cancel() }
            status = "Generating speech locally"
            recording = true
            mark("synthesis")
            try movie.sample(view)
            capture = Task { [weak self] in
                do {
                    while !Task.isCancelled {
                        try await Task.sleep(for: .milliseconds(125))
                        guard let self, self.active, self.window.isVisible else { return }
                        try movie.sample(view)
                    }
                } catch is CancellationError {} catch {
                    self?.failedCapture = true
                    self?.stop()
                }
            }
            do {
                let samples = try await SpokenSample.samples(sample)
                status = "Transcribing with local Whisper"
                mark("decoding")
                let start = ContinuousClock.now
                let output = try await Whisper.transcribeSample(
                    samples, in: folder.appending(path: "weights", directoryHint: .isDirectory))
                let delta = start.duration(to: .now).components
                let ms = Double(delta.seconds) * 1000 + Double(delta.attoseconds) / 1e15
                let request = try Self.validate(output, against: expected)
                let filtered = try await studio.protectText(output)
                guard filtered.text == output, filtered.labels == ["PUBLIC"], !Self.openPlayer(),
                    studio.draft.isEmpty, !studio.microphoneActive, !studio.live.active,
                    studio.active.isEmpty, !studio.music.visible, !studio.music.canRevoke,
                    !studio.emergency, active, window.isVisible
                else { throw CancellationError() }
                try Task.checkCancellation()
                heard = output
                episode = request
                status = "Checking the final transcript in Live"
                mark("routing")
                let source = GeneratedUtterance()
                studio.live.start(studio, listen: true, window: false, lookup: false, using: source)
                session = studio.live.id
                guard session != nil, let send = source.take(), !studio.live.windowEnabled,
                    !studio.live.lookupAllowed, studio.live.sharing.isEmpty
                else { throw UserIssue("Live unavailable.") }
                send(.final(output, confident: true, latencyMs: ms))
                try await follow(request)
            } catch is CancellationError {
                status = "Voice test stopped"
                mark("interrupted")
            } catch {
                status = "A check failed. Inspect the player before trying again."
                mark("unverified")
            }
            if let session, session == studio.live.id { studio.live.stop(studio) }
            self.session = nil
            showReview = false
            if !Task.isCancelled { try await Task.sleep(for: .seconds(2)) }
            capture?.cancel()
            recording = false
            try movie.sample(view)
            try await movie.finish()
            saved = true
            mark(result ? "saved-verified" : "saved-unverified")
        } catch {
            status = "Couldn’t complete the voice check. No automatic retry."
            mark(failedCapture ? "encoder-failed" : "setup-or-save-failed")
        }
    }

    private func follow(_ request: MusicRequest) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(100))
        for _ in 0..<100 where studio.music.request == nil && studio.live.id == session {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let session, studio.live.id == session, studio.music.request == request,
            studio.music.needsReview, !studio.music.busy, !studio.music.canRevoke
        else { throw UserIssue("The final command did not reach review.") }
        showReview = true
        while .now < deadline, !Task.isCancelled, active, studio.live.id == session,
            studio.music.request == request, !studio.emergency, window.isVisible
        {
            let music = studio.music
            appOpened = appOpened || Self.openPlayer()
            if !music.needsReview {
                result = music.verified && appOpened
                status = result ? "Spotify reports this track is playing." : music.message
                mark(result ? "playing" : "unconfirmed")
                return
            }
            if music.outputReview != nil {
                status = "Confirm the matching track and your speaker"
                mark("speaker")
            } else if music.busy {
                status = appOpened ? "Checking the player’s response" : "Opening the player"
                mark(appOpened ? "player-open" : "search")
            } else {
                status = "Review the spoken request"
                mark("review")
            }
            try await Task.sleep(for: .milliseconds(110))
        }
        throw CancellationError()
    }
}

@MainActor private final class GeneratedUtterance: SpeechRecognizer {
    typealias Callback = @MainActor @Sendable (VoiceEvent) -> Void
    private var callback: Callback?
    private var started = false

    func start(_ mode: VoiceMode, configuration: VoiceConfiguration, receive: @escaping Callback) {
        guard mode == .continuous, !configuration.appleNetwork, !started else { return }
        started = true
        callback = receive
    }

    func take() -> Callback? { defer { callback = nil }; return callback }
    func finish() { cancel() }
    func cancel() { callback = nil }
}
