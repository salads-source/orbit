import AppKit
import Foundation
import OrbitAudio
import OrbitCore
import SwiftUI
import XCTest

@testable import OrbitUI

private let song = MusicTrack(id: "first", title: "Soft Rain", artist: "Paper Planes")
private let example = "Open Spotify and play Soft Rain by Paper Planes"

@MainActor private final class PlaybackMicrophone: SpeechRecognizer {
    typealias Callback = @MainActor @Sendable (VoiceEvent) -> Void
    private(set) var last: Callback?

    func start(_ mode: VoiceMode, configuration: VoiceConfiguration, receive: @escaping Callback) {
        XCTAssertFalse(configuration.appleNetwork)
        self.last = receive
    }

    func finish() { XCTFail("External playback must discard pending speech.") }
    func cancel() { last = nil }
}

private actor TestPlayer: MusicPlayer {
    private let results: [MusicTrack]
    private let reply: MusicTrack?
    private let delayed: Bool
    private(set) var searches = 0
    private(set) var plays = [MusicTrack]()
    private var reads = 0
    private let onPlay: @MainActor @Sendable () -> Void
    private var waiting: CheckedContinuation<Void, Never>?

    init(
        _ results: [MusicTrack] = [song], reply: MusicTrack? = song, delayed: Bool = false,
        onPlay: @escaping @MainActor @Sendable () -> Void = {}
    ) {
        self.results = results
        self.reply = reply
        self.delayed = delayed
        self.onPlay = onPlay
    }

    var suspended: Bool { waiting != nil }

    func release() {
        waiting?.resume()
        waiting = nil
    }

    func search(_ request: MusicRequest, check: MusicCheck) async throws -> [MusicTrack] {
        searches += 1
        if delayed { await withCheckedContinuation { waiting = $0 } }
        return results
    }

    func play(_ track: MusicTrack, check: MusicCheck) async throws {
        try await check()
        await onPlay()
        plays.append(track)
        reads = 0
    }

    func playing() throws -> MusicTrack? {
        reads += 1
        if reads > 1 { throw UserIssue("Player disconnected.") }
        return reply
    }
}

@MainActor final class MusicPlaybackTests: XCTestCase {
    private func studio() -> Studio {
        let studio = Studio(
            testDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString))
        studio.connection = .online
        studio.environment.installed = { name in
            let service: MusicService = name == "Spotify" ? .spotify : .music
            return CommandApp(
                name: name, bundle: service.bundle, url: URL(fileURLWithPath: "/synthetic/\(name).app"),
                pid: nil)
        }
        studio.environment.foreground = {
            XCTFail("Named songs must never inspect the foreground app"); throw CancellationError()
        }
        studio.live.start(studio, listen: false, window: false, lookup: false)
        return studio
    }

    private func settle(_ condition: () async -> Bool) async throws {
        let until = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < until {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Playback test did not settle.")
    }

    private func playback(with player: TestPlayer) -> MusicPlayback {
        MusicPlayback(filter: { _, text in ProtectedText(text: text, labels: ["PUBLIC"]) }) {
            _, _, _ in player
        }
    }

    private func reviewOutput(_ music: MusicPlayback, in studio: Studio) async throws {
        try await settle { music.outputReview != nil || !music.busy }
        let review = try XCTUnwrap(music.outputReview)
        music.confirmOutput(review.id, in: studio)
    }

    func testReturningToFindSongAfterAnAppSwitchKeepsOnlyTheNamedSearch() async throws {
        let studio = studio()
        defer { studio.live.stop(studio) }
        let player = TestPlayer()
        let music = playback(with: player)
        _ = try await music.handle(example, studio: studio)
        let review = try XCTUnwrap(music.searchReviewID)
        studio.foregroundChanged()
        studio.foregroundChanged()
        music.approveSearch(review, in: studio)
        music.approveSearch(review, in: studio)
        try await settle { music.outputReview != nil || !music.busy }
        let searches = await player.searches
        let plays = await player.plays
        XCTAssertEqual(searches, 1)
        XCTAssertNotNil(music.outputReview)
        XCTAssertTrue(plays.isEmpty)
        music.cancel()
    }

    func testOldFindButtonCannotApproveALaterIdenticalRequest() async throws {
        let studio = studio()
        defer { studio.live.stop(studio) }
        let music = MusicPlayback(connect: { _, _, _ in
            XCTFail("A stale search review reached a player")
            throw CancellationError()
        })
        _ = try await music.handle(example, studio: studio)
        let old = try XCTUnwrap(music.searchReviewID)
        music.cancel()
        _ = try await music.handle(example, studio: studio)
        let current = try XCTUnwrap(music.searchReviewID)
        XCTAssertNotEqual(current, old)
        studio.foregroundChanged()
        music.approveSearch(old, in: studio)
        XCTAssertEqual(music.searchReviewID, current)
        XCTAssertFalse(music.busy)
        music.cancel()
    }

    func testSwitchingAppsNeverOverridesAnEditOrRevocationBeforeSearch() async throws {
        for variant in 0..<6 {
            let studio = studio()
            defer { studio.live.stop(studio) }
            let music = MusicPlayback(connect: { _, _, _ in
                XCTFail("Changed authority reached player")
                throw CancellationError()
            })
            _ = try await music.handle(example, studio: studio)
            let id = try XCTUnwrap(music.searchReviewID)
            studio.foregroundChanged()
            switch variant {
            case 0: studio.draft = "Another song"
            case 1: studio.preferences.readOnly = true
            case 2: studio.preferences.excludedApps = [MusicService.spotify.bundle]
            case 3: studio.connection = .offline
            case 4: studio.live.stop(studio)
            default: studio.commandSession = UUID()
            }
            music.approveSearch(id, in: studio)
            XCTAssertFalse(music.needsReview)
            XCTAssertFalse(music.busy)
            XCTAssertFalse(music.verified)
            XCTAssertFalse(music.message.isEmpty)
        }
    }

    func testOneRequestWaitsForTheCheckedOutputAndPlaysOnce() async throws {
        let studio = studio()
        defer { studio.live.stop(studio) }
        let id = String(repeating: "J", count: 22)
        let track = MusicTrack(
            id: id, title: song.title, artist: "Morning Tides",
            credits: [
                .init(id: String(repeating: "H", count: 22), name: "Morning Tides"),
                .init(id: String(repeating: "A", count: 22), name: song.artist),
            ])
        let player = TestPlayer(
            [track], reply: MusicTrack(id: id, title: song.title, artist: "Morning Tides, Paper Planes"))
        let music = playback(with: player)
        _ = try await music.handle(example, studio: studio)
        XCTAssertNil(music.outputReview)
        music.approve(in: studio)
        try await settle { music.outputReview != nil }
        let review = try XCTUnwrap(music.outputReview)
        XCTAssertEqual(review.artists, "Morning Tides, Paper Planes")
        music.approve(in: studio)
        music.confirmOutput(UUID(), in: studio)
        XCTAssertEqual(music.outputReview?.id, review.id)
        let beforeApproval = await player.plays
        XCTAssertTrue(beforeApproval.isEmpty)
        studio.foregroundChanged()  // Switch to the player's device menu.
        studio.foregroundChanged()  // Return to the Orbit review.
        music.confirmOutput(review.id, in: studio)
        music.confirmOutput(review.id, in: studio)
        try await settle { !music.needsReview }
        let searches = await player.searches
        let dispatched = await player.plays
        XCTAssertEqual(searches, 1)
        XCTAssertEqual(dispatched, [track])
        XCTAssertTrue(music.verified)
        XCTAssertNil(music.outputReview)
        XCTAssertFalse(music.canRevoke)
    }

    func testOneTimeSearchCanOpenAClosedPlayerButNeverStartsPlayback() async throws {
        let studio = studio()
        defer { studio.live.stop(studio) }
        let player = TestPlayer()
        var opens = 0
        let music = MusicPlayback(
            filter: { _, text in ProtectedText(text: text, labels: ["PUBLIC"]) }
        ) { app, service, check in
            try check()
            XCTAssertNil(app.pid)
            XCTAssertEqual(service, .spotify)
            opens += 1
            studio.foregroundChanged()
            return player
        }
        music.allowNextSpotifySearch(in: studio)
        _ = try await music.handle(example, studio: studio)
        try await settle { music.outputReview != nil }
        let first = try XCTUnwrap(music.outputReview)
        let played = await player.plays
        XCTAssertTrue(played.isEmpty)
        XCTAssertEqual(opens, 1)
        XCTAssertFalse(music.canRevoke)
        music.confirmOutput(first.id, in: studio)
        try await settle { music.verified }
        _ = try await music.handle(example, studio: studio)
        XCTAssertTrue(music.needsReview)
        XCTAssertFalse(music.busy)
        XCTAssertNil(music.outputReview)
        XCTAssertEqual(opens, 1)
        let searches = await player.searches
        let after = await player.plays
        XCTAssertEqual(searches, 1)
        XCTAssertEqual(after, [song])
        music.cancel()
    }

    func testSearchConsentDoesNotFollowAnotherSessionPlayerOrPolicy() async throws {
        for change in 0..<5 {
            let studio = studio()
            let player = TestPlayer()
            let music = playback(with: player)
            music.allowNextSpotifySearch(in: studio)
            var command = example
            switch change {
            case 0:
                studio.live.stop(studio)
                studio.live.start(studio, listen: false, window: false, lookup: false)
            case 1: command = "Play Soft Rain by Paper Planes on Apple Music"
            case 2:
                studio.customPatterns = "New private phrase"
                XCTAssertFalse(studio.live.active)
                studio.live.start(studio, listen: false, window: false, lookup: false)
            case 3: music.cancel()
            default: command = "Play Soft Rain on Spotify"
            }
            _ = try await music.handle(command, studio: studio)
            if music.needsArtist { try await music.specifyArtist(song.artist, studio: studio) }
            XCTAssertFalse(music.busy)
            XCTAssertTrue(music.needsReview)
            let searches = await player.searches
            XCTAssertEqual(searches, 0)
            music.cancel()
            studio.live.stop(studio)
        }
    }

    func testChangedOrCancelledOutputReviewNeverStartsPlayback() async throws {
        for change in 0..<6 {
            let studio = studio()
            let player = TestPlayer()
            let music = playback(with: player)
            _ = try await music.handle(example, studio: studio)
            music.remember = true
            music.approve(in: studio)
            try await settle { music.outputReview != nil }
            let id = try XCTUnwrap(music.outputReview?.id)
            switch change {
            case 0: music.cancel()
            case 1: studio.draft = "New command"
            case 2: studio.live.stop(studio)
            case 3: studio.emergency = true
            case 4: studio.preferences.readOnly = true
            default: studio.preferences.excludedApps.insert(MusicService.spotify.bundle)
            }
            music.confirmOutput(id, in: studio)
            try await settle { !music.busy }
            let dispatched = await player.plays
            XCTAssertTrue(dispatched.isEmpty)
            XCTAssertNil(music.outputReview)
            XCTAssertFalse(music.verified)
            XCTAssertFalse(music.canRevoke)
            studio.live.stop(studio)
        }
    }

    func testNoReusedApprovalBetweenSearchResults() async throws {
        let studio = studio()
        defer { studio.live.stop(studio) }
        let player = TestPlayer()
        let music = playback(with: player)
        _ = try await music.handle(example, studio: studio)
        music.approve(in: studio)
        try await settle { music.outputReview != nil }
        let old = try XCTUnwrap(music.outputReview?.id)
        music.cancel()
        _ = try await music.handle(example, studio: studio)
        music.approve(in: studio)
        try await settle { music.outputReview != nil }
        music.confirmOutput(old, in: studio)
        XCTAssertNotEqual(music.outputReview?.id, old)
        let dispatched = await player.plays
        XCTAssertTrue(dispatched.isEmpty)
        music.cancel()
    }

    func testExternalPlaybackStopsListeningBeforeDispatchEvenIfVerificationFails() async throws {
        for confirmed in [true, false] {
            let studio = studio()
            defer { studio.live.stop(studio) }
            let mic = PlaybackMicrophone()
            studio.live.unmute(studio, using: mic)
            let stale = try XCTUnwrap(mic.last)
            let player = TestPlayer(reply: confirmed ? song : nil) {
                XCTAssertFalse(studio.listeningContinuously)
                XCTAssertFalse(studio.microphoneActive)
                XCTAssertNil(mic.last)
            }
            let music = playback(with: player)
            _ = try await music.handle(example, studio: studio)
            music.approve(in: studio)
            try await reviewOutput(music, in: studio)
            try await settle { !music.needsReview }
            let plays = await player.plays
            XCTAssertEqual(plays, [song])
            XCTAssertEqual(music.verified, confirmed)
            XCTAssertTrue(studio.live.active)
            XCTAssertFalse(studio.listeningContinuously)
            XCTAssertTrue(studio.status?.contains("mic") == true)
            stale(.final("Open Mail", confident: true, latencyMs: 7))
            XCTAssertTrue(studio.draft.isEmpty)
            XCTAssertFalse(studio.launching)
            studio.live.unmute(studio, using: mic)
            XCTAssertTrue(studio.microphoneActive)
        }
    }

    func testNoListeningNoticeForTextOrSearchFailure() async throws {
        for listen in [true, false] {
            let studio = studio()
            defer { studio.live.stop(studio) }
            let mic = PlaybackMicrophone()
            if listen { studio.live.unmute(studio, using: mic) }
            let player = TestPlayer(listen ? [] : [song], reply: nil)
            let music = playback(with: player)
            _ = try await music.handle(example, studio: studio)
            music.approve(in: studio)
            if !listen { try await reviewOutput(music, in: studio) }
            try await settle { !music.needsReview }
            let plays = await player.plays
            XCTAssertEqual(plays.count, listen ? 0 : 1)
            XCTAssertFalse(music.verified)
            XCTAssertNil(studio.status)
            XCTAssertEqual(studio.listeningContinuously, listen)
        }
    }

    func testExplicitRequestsAndUnrelatedWebsites() throws {
        for text in [
            example, "Orbit, please play Soft Rain by Paper Planes on Spotify.",
            "Hey, can you open Spotify and play Soft Rain by Paper Planes?",
            "Open Spotify and start playing Soft Rain by Paper Planes",
            "Put on Soft Rain by Paper Planes on Spotify",
            "Listen to Soft Rain by Paper Planes in Spotify",
            "Can you open Spotify, then play “Soft Rain” by “Paper Planes”?",
            "Play Soft Rain by Paper Planes in Spotify", "Play Soft Rain by Paper Planes using Spotify",
        ] {
            XCTAssertEqual(
                try MusicRequest.parse(text),
                MusicRequest(service: .spotify, title: song.title, artist: song.artist), text)
        }
        for text in [
            "Play Soft Rain by Paper Planes on Apple Music",
            "Open Music and play Soft Rain by Paper Planes",
        ] {
            XCTAssertEqual(try MusicRequest.parse(text)?.service, .music)
        }
        for text in [
            "Open Spotify", "Open chess and play it", "play 2048", "Open https://spotify.com",
            "Tell me the title of this song", "Play Soft Rain by Paper Planes",
        ] {
            XCTAssertNil(try MusicRequest.parse(text))
        }
    }

    func testOnlyANamedMusicAppCanOfferArtistClarification() throws {
        for command in [
            "Open Spotify and start playing Soft Rain.",
            "Open Spotify, then put on Soft Rain",
            "Please play Soft Rain on Spotify",
            "Start playing Soft Rain using Spotify",
            "Listen to Soft Rain in the Spotify app",
        ] {
            let prompt = try XCTUnwrap(MusicPrompt.parse(command))
            XCTAssertEqual(prompt.service, .spotify)
            XCTAssertEqual(prompt.title, song.title)
            XCTAssertNil(prompt.request)
        }
        let quoted = try XCTUnwrap(MusicPrompt.parse("Put on “Trees by Water” on Apple Music"))
        XCTAssertEqual(quoted.title, "Trees by Water")
        XCTAssertEqual(quoted.service, .music)
        XCTAssertNil(quoted.request)
        let explicit = try XCTUnwrap(
            MusicPrompt.parse("Open Music and listen to “Trees by Water” by Paper Planes"))
        XCTAssertEqual(explicit.request?.artist, song.artist)
        for command in [
            "Play a game", "Start playing Shifting Tiles", "Listen to this page",
            "Put on a podcast", "Open spotify.com and play Soft Rain", "Listen to Soft Rain on Radio",
        ] {
            XCTAssertNil(try MusicPrompt.parse(command))
        }
        for command in [
            "Play https://example.org on Spotify", "Open Spotify and play Soft Rain by",
            "Put on Soft Rain on Apple Music then send a message", "Listen to a song on Spotify web",
        ] {
            XCTAssertThrowsError(try MusicPrompt.parse(command))
        }
    }

    func testLivePromptBindsArtistToThisSongAndApp() async throws {
        let studio = studio()
        let command = "Open Spotify and start playing Soft Rain"
        studio.draft = command
        studio.live.route(command, in: studio) { XCTFail("Unexpected fallback") }
        try await settle { !studio.launching }
        let music = studio.music
        let prompt = try XCTUnwrap(music.artistPromptID)
        XCTAssertTrue(music.needsArtist && music.needsReview && music.visible)
        XCTAssertNil(music.request)
        let view = NSHostingView(rootView: MusicPlaybackPane().environment(studio).frame(width: 490))
        XCTAssertGreaterThan(view.fittingSize.height, 50)
        XCTAssertLessThan(view.fittingSize.height, 175)
        music.approve(in: studio)
        XCTAssertFalse(music.busy)
        try await music.specifyArtist(song.artist, studio: studio)
        XCTAssertEqual(
            music.request, MusicRequest(service: .spotify, title: song.title, artist: song.artist))
        XCTAssertNil(music.artistPromptID)
        XCTAssertFalse(music.needsArtist)
        XCTAssertTrue(music.needsReview)
        XCTAssertFalse(music.busy)
        music.cancel()
        _ = try await music.handle(command, studio: studio)
        XCTAssertNotEqual(music.artistPromptID, prompt)
        studio.live.stop(studio)
        do {
            try await music.specifyArtist(song.artist, studio: studio)
            XCTFail("Ended session accepted a delayed reply")
        } catch {}
        XCTAssertFalse(music.visible)
    }

    func testReusedPermissionStillWaitsForArtistBeforeAnySearch() async throws {
        let studio = studio()
        let player = TestPlayer()
        let music = playback(with: player)
        _ = try await music.handle(example, studio: studio)
        music.remember = true
        music.approve(in: studio)
        try await reviewOutput(music, in: studio)
        try await settle { !music.needsReview }
        _ = try await music.handle("Play Soft Rain on Spotify", studio: studio)
        XCTAssertTrue(music.needsArtist)
        XCTAssertTrue(music.canRevoke)
        music.approve(in: studio)
        for invalid in ["", "https://example.org", "One and then open Mail", "Paper on Apple Music"] {
            do {
                try await music.specifyArtist(invalid, studio: studio)
                XCTFail("Accepted ambiguous response")
            } catch {}
        }
        music.artistDraft = "An unfinished name"
        do {
            try await music.specifyArtist(song.artist, studio: studio)
            XCTFail("Overwrote typed information")
        } catch {}
        XCTAssertEqual(music.artistDraft, "An unfinished name")
        let searches = await player.searches
        XCTAssertEqual(searches, 1)
        music.artistDraft = song.artist
        try await music.specifyArtist(song.artist, studio: studio)
        try await settle { !music.needsReview }
        let played = await player.plays
        XCTAssertEqual(played, [song, song])
        XCTAssertTrue(music.verified)
        XCTAssertTrue(music.artistDraft.isEmpty)
        music.cancel()
    }

    func testRefusesConflictingAppsWebAddressesAndAmbiguousMetadata() {
        for text in [
            "Play Soft Rain on Spotify", "Open Spotify and play example.org by Test",
            "Open Spotify and play https://music.example by Paper",
            "Open Spotify and play Soft Rain by Paper on Apple Music",
            "Play Soft Rain by Paper on Spotify web player",
            "Open Spotify and play Soft Rain by Paper then open Mail",
            "Play Foo by Bar by Baz on Spotify", "Play Soft Rain by Paper; delete it on Spotify",
            "Play Spotify:track:abc by Paper on Spotify", "Play Soft Rain by \u{202E}evil on Spotify",
        ] {
            XCTAssertThrowsError(try MusicRequest.parse(text), text)
        }
    }

    func testLiveReviewAlwaysPrecedesOpeningAndStopsCleanly() async throws {
        let studio = studio()
        studio.draft = example
        studio.live.route(example, in: studio) { XCTFail("Unexpected web fallback") }
        try await settle { !studio.launching }
        XCTAssertTrue(studio.music.needsReview)
        XCTAssertTrue(studio.music.visible)
        XCTAssertFalse(studio.music.busy)
        XCTAssertEqual(studio.music.request?.service, .spotify)
        XCTAssertFalse(studio.music.remember)
        XCTAssertTrue(studio.draft.isEmpty)
        let view = NSHostingView(rootView: MusicPlaybackPane().environment(studio).frame(width: 490))
        XCTAssertEqual(view.fittingSize.width, 490, accuracy: 1)
        XCTAssertGreaterThan(view.fittingSize.height, 80)
        XCTAssertLessThan(view.fittingSize.height, 240)
        studio.live.stop(studio)
        XCTAssertFalse(studio.music.visible)
        XCTAssertFalse(studio.music.needsReview)
    }

    func testStopDuringAppResolutionCannotRecreateAReview() async throws {
        let studio = studio()
        let music = MusicPlayback()
        let installed = studio.environment.installed
        studio.environment.installed = { name in
            music.cancel()
            return try await installed(name)
        }
        do {
            _ = try await music.handle(example, studio: studio)
            XCTFail("A cancelled lookup resurfaced.")
        } catch is CancellationError {}
        XCTAssertFalse(music.visible)
        XCTAssertFalse(music.needsReview)
    }

    func testLookupThenOneDispatchAndVerifiedPlaybackWithScopedOptionalPermit() async throws {
        let studio = studio()
        let player = TestPlayer()
        let music = playback(with: player)
        _ = try await music.handle(example, studio: studio)
        let beforeApproval = await player.searches
        XCTAssertEqual(beforeApproval, 0)
        music.remember = true
        music.approve(in: studio)
        music.approve(in: studio)
        try await reviewOutput(music, in: studio)
        try await settle { !music.needsReview }
        XCTAssertTrue(music.verified)
        XCTAssertTrue(music.canRevoke)
        _ = try await music.handle(example, studio: studio)
        try await settle { !music.needsReview }
        let plays = await player.plays
        XCTAssertEqual(plays, [song, song])
        _ = try await music.handle("Play Soft Rain by Paper Planes on Apple Music", studio: studio)
        XCTAssertTrue(music.needsReview)
        XCTAssertFalse(music.busy)
        XCTAssertFalse(music.canRevoke)
        music.cancel()
        _ = try await music.handle(example, studio: studio)
        XCTAssertTrue(music.needsReview)
        XCTAssertFalse(music.busy)
        music.cancel()
    }

    func testNeverPlayWrongOrDuplicateVersions() async throws {
        let studio = studio()
        for results in [
            [], [MusicTrack(id: "1", title: "Soft Rain (Live)", artist: song.artist)],
            [MusicTrack(id: "1", title: song.title, artist: "Paper")],
            [song, MusicTrack(id: "2", title: song.title, artist: song.artist)],
        ] {
            let player = TestPlayer(results)
            let music = playback(with: player)
            _ = try await music.handle(example, studio: studio)
            music.approve(in: studio)
            try await settle { !music.needsReview }
            let plays = await player.plays
            XCTAssertEqual(plays, [])
            XCTAssertFalse(music.verified)
        }
    }

    func testMismatchedIdentityAndNoEvidenceNeverRetryPlayback() async throws {
        let studio = studio()
        for reply in [
            nil, MusicTrack(id: "2", title: song.title, artist: song.artist),
            MusicTrack(id: song.id, title: song.title, artist: "Someone else"),
            MusicTrack(id: song.id, title: "Other song", artist: song.artist),
        ] {
            let player = TestPlayer(reply: reply)
            let music = playback(with: player)
            _ = try await music.handle(example, studio: studio)
            music.remember = true
            music.approve(in: studio)
            try await reviewOutput(music, in: studio)
            try await settle { !music.needsReview }
            let plays = await player.plays
            XCTAssertEqual(plays, [song])
            XCTAssertFalse(music.verified)
            XCTAssertFalse(music.canRevoke)
        }
    }

    func testInterruptionStopsSuspendedSearch() async throws {
        for change in 0..<5 {
            let studio = studio()
            let player = TestPlayer(delayed: true)
            let music = playback(with: player)
            _ = try await music.handle(example, studio: studio)
            music.approve(in: studio)
            try await settle { await player.suspended }
            switch change {
            case 0: music.cancel()
            case 1: studio.draft = "A different command"
            case 2: studio.live.stop(studio)
            case 3: studio.emergency = true
            default: studio.preferences.readOnly = true
            }
            await player.release()
            try await settle { !music.busy }
            let plays = await player.plays
            XCTAssertEqual(plays, [])
            XCTAssertFalse(music.verified)
        }
    }

    func testEachFieldAndCombinedQueryAreFilteredBeforeConnecting() async throws {
        enum Rejection: CaseIterable { case title, artist, combined, unavailable, stale }
        for rejection in Rejection.allCases {
            let studio = studio()
            var inspected = [String]()
            let music = MusicPlayback(
                filter: { studio, text in
                    inspected.append(text)
                    switch rejection {
                    case .title where text == song.title:
                        return ProtectedText(text: "[hidden]", labels: ["PUBLIC"])
                    case .artist where text == song.artist:
                        return ProtectedText(text: text, labels: ["PERSONAL"])
                    case .combined where text == song.title + " " + song.artist:
                        return ProtectedText(text: text, labels: ["CONFIDENTIAL"])
                    case .unavailable:
                        throw UserIssue("sensitive diagnostic")
                    case .stale:
                        studio.draft = "A new command"
                    default: break
                    }
                    return ProtectedText(text: text, labels: ["PUBLIC"])
                },
                connect: { _, _, _ in
                    XCTFail("Opened a player despite a protected or stale request")
                    throw CancellationError()
                })
            _ = try await music.handle(example, studio: studio)
            music.remember = true
            music.approve(in: studio)
            try await settle { !music.needsReview }
            XCTAssertFalse(music.verified)
            XCTAssertFalse(music.canRevoke)
            XCTAssertFalse(music.message.contains("sensitive diagnostic"))
            var expected = [song.title]
            if rejection == .artist || rejection == .combined { expected.append(song.artist) }
            if rejection == .combined { expected.append(song.title + " " + song.artist) }
            XCTAssertEqual(inspected, expected)
        }
    }

    func testAppImpersonationStaleReviewAndPrivacyRestrictionsPreventOpening() async throws {
        for variant in 0..<6 {
            let studio = studio()
            let music = MusicPlayback(connect: { _, _, _ in
                XCTFail("No player should be launched")
                throw CancellationError()
            })
            switch variant {
            case 0:
                studio.environment.installed = { name in
                    CommandApp(
                        name: name, bundle: "untrusted.client",
                        url: URL(fileURLWithPath: "/fake/Spotify.app"), pid: 2)
                }
            case 1: studio.preferences.readOnly = true
            case 2: studio.preferences.excludedApps = [MusicService.spotify.bundle]
            case 3:
                var mask = MaskSet()
                mask.hidden = ["synthetic"]
                studio.preferences.masks["native:" + MusicService.spotify.bundle] = mask
            case 4: studio.connection = .offline
            default:
                _ = try await music.handle(example, studio: studio)
                studio.draft = "Changed draft"
                music.approve(in: studio)
                XCTAssertFalse(music.busy)
                XCTAssertFalse(music.verified)
                continue
            }
            if !studio.live.active {
                studio.live.start(studio, listen: false, window: false, lookup: false)
            }
            do {
                _ = try await music.handle(example, studio: studio)
                XCTFail("Unexpected approval")
            } catch {}
            XCTAssertFalse(music.needsReview)
        }
    }
}

#if DEBUG && ORBIT_ENGINE_TEST
    /// Exercise the real local privacy engine. Both app resolution and the
    /// player are synthetic, so even the successful request stays offline.
    @MainActor final class MusicPlaybackPrivacyEngineTests: XCTestCase {
        private func settled(_ music: MusicPlayback) async throws {
            for _ in 0..<400 where music.busy { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(music.busy)
            XCTAssertFalse(music.needsReview)
        }

        func testSavedGrantCannotBypassPrivacyOnCompleteOrSplitRequest() async throws {
            let root = URL(filePath: "/private/tmp/orbit-music-" + UUID().uuidString)
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let studio = Studio(testDirectory: root)
            studio.preferences.onboarded = true
            studio.customPatterns = "Hidden Quartet\nWinter Orchard"
            studio.environment.installed = { name in
                CommandApp(
                    name: name, bundle: MusicService.spotify.bundle,
                    url: URL(fileURLWithPath: "/synthetic/Spotify.app"), pid: nil)
            }
            await studio.connect()
            do {
                guard studio.connection == .online else { throw UserIssue("Engine unavailable") }
                studio.live.start(studio, listen: false, window: false, lookup: false)
                for (title, artist) in [
                    ("S1234567D by Paper Planes", nil),
                    ("Soft Rain", "Hidden Quartet"),
                    ("Winter", "Orchard"),
                ] {
                    let player = TestPlayer()
                    var connections = 0
                    let music = MusicPlayback(connect: { _, _, _ in
                        connections += 1
                        return player
                    })
                    _ = try await music.handle(example, studio: studio)
                    music.remember = true
                    music.approve(in: studio)
                    for _ in 0..<400 where music.outputReview == nil && music.busy {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    let review = try XCTUnwrap(music.outputReview)
                    music.confirmOutput(review.id, in: studio)
                    try await settled(music)
                    XCTAssertTrue(music.verified && music.canRevoke)
                    _ = try await music.handle("Play \(title) on Spotify", studio: studio)
                    if let artist {
                        XCTAssertTrue(music.needsArtist)
                        try await music.specifyArtist(artist, studio: studio)
                    }
                    try await settled(music)
                    XCTAssertEqual(connections, 1)
                    let searches = await player.searches
                    XCTAssertEqual(searches, 1)
                    XCTAssertFalse(music.verified)
                    XCTAssertFalse(music.canRevoke)
                    XCTAssertTrue(music.message.contains("privacy"))
                    XCTAssertFalse(music.message.contains(title))
                    music.cancel()
                }
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
            } catch {
                await studio.shutdown()
                throw error
            }
            await studio.shutdown()
        }
    }
#endif
