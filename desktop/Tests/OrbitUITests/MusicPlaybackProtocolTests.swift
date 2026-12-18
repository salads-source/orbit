import ApplicationServices
import Foundation
import XCTest

@testable import OrbitUI

/// Exercise actual typed Apple-event descriptors. The injected transport
/// records only synthetic in-process messages. It never sends an Apple event.
final class MusicPlaybackProtocolTests: XCTestCase {
    private typealias Descriptor = NSAppleEventDescriptor
    private let song = MusicRequest(service: .spotify, title: "Day & Night", artist: "A/B Club")
    private let trackID = "1234567890abcdefABCDEF"

    func testSearchEncodingAndCanonicalSpotifyLinks() throws {
        let address = try XCTUnwrap(song.spotifySearch)
        XCTAssertEqual(address.absoluteString, "spotify:search:Day%20%26%20Night%20A%2FB%20Club")
        let injected = MusicRequest(service: .spotify, title: "x:?action=play#next", artist: "y")
        XCTAssertEqual(
            injected.spotifySearch?.absoluteString, "spotify:search:x%3A%3Faction%3Dplay%23next%20y")
        XCTAssertNil(MusicRequest(service: .music, title: "x", artist: "y").spotifySearch)
        XCTAssertEqual(
            SpotifyReference("https://open.spotify.com/intl-fr/track/" + trackID), .track(trackID))
        for prefix in [
            "spotify:track:", "https://open.spotify.com/track/", "https://xpui.app.spotify.com/track/",
        ] {
            XCTAssertEqual(SpotifyReference(prefix + trackID), .track(trackID))
        }
        for bad in [
            "https://open.spotify.com.evil/track/" + trackID,
            "https://user@open.spotify.com/track/" + trackID,
            "https://open.spotify.com:444/track/" + trackID, "spotify:artist:" + trackID,
            "spotify:track:" + trackID + ":other", "spotify:album:" + trackID, "spotify:track:123",
        ] {
            XCTAssertNil(SpotifyReference.trackID(bad))
        }
    }

    func testSearchEvidenceNeverPairsDifferentRowsOrOtherFields() throws {
        let title = SpotifyLink(reference: .track(trackID), label: "day & night")
        let artist = SpotifyLink(reference: .artist(String(trackID.reversed())), label: "A/B CLUB")
        var result = SpotifySurface(searches: ["Old query"], rows: [[title, artist]])
        XCTAssertNil(result.matches(song))
        result.searches = [song.query, song.query]
        XCTAssertNil(result.matches(song))
        result.searches = [song.query]
        result.rows = [[title], [artist]]
        XCTAssertEqual(result.matches(song), [])
        result.rows = [[title, artist, artist]]
        XCTAssertEqual(result.matches(song), [])
        result.rows = [[title, artist]]
        let found = try song.exact(XCTUnwrap(result.matches(song)))
        XCTAssertEqual(found.id, trackID)
        XCTAssertFalse(MusicRequest.same("Cafe", "Café"))
        XCTAssertFalse(MusicRequest.same("Song", "Song (Remix)"))
    }

    private var titleLink: SpotifyLink {
        SpotifyLink(reference: .track(trackID), label: song.title)
    }

    private func artistLink(_ name: String, _ key: String) -> SpotifyLink {
        SpotifyLink(reference: .artist(String(repeating: key, count: 22)), label: name)
    }

    private var collaboration: [SpotifyLink] {
        [titleLink, artistLink("Fox, Kite & Co", "a"), artistLink(song.artist, "b")]
    }

    private func results(_ rows: [[SpotifyLink]]) throws -> [MusicTrack] {
        try XCTUnwrap(SpotifySurface(searches: [song.query], rows: rows).matches(song))
    }

    func testOnlyTransientAXFailureCanRereadBeforePlayback() throws {
        let scan = SpotifySurface(searches: [song.query], rows: [collaboration]).scan(song)
        let track = try song.exact(results([collaboration]))
        XCTAssertEqual(try scan.review(song, approved: track, attempt: 0), .validated)
        for index in 0..<2 {
            XCTAssertEqual(
                try SpotifyScan.transitioning.review(song, approved: track, attempt: index),
                .readAgain)
        }
        XCTAssertThrowsError(try SpotifyScan.transitioning.review(song, approved: track, attempt: 2))
        let failures: [SpotifyScan] = [
            .windowUnavailable, .missingSearch, .changedQuery, .noRows, .noLinks, .results([]),
        ]
        for failure in failures {
            XCTAssertThrowsError(try failure.review(song, approved: track, attempt: 0))
        }
    }

    func testScanDiagnosesMissingEvidenceWithoutEchoingTheActualQuery() throws {
        var surface = SpotifySurface()
        XCTAssertEqual(surface.scan(song), .missingSearch)
        surface.searches = ["OTHER-PRIVATE-SEARCH"]
        XCTAssertEqual(surface.scan(song), .changedQuery)
        XCTAssertFalse(surface.scan(song).issue.localizedDescription.contains("OTHER-PRIVATE"))
        surface.searches = [song.query]
        XCTAssertEqual(surface.scan(song), .noRows)
        surface.rows = [[artistLink("Someone", "b")]]
        XCTAssertEqual(surface.scan(song), .noLinks)
    }

    func testLinkedCollaboratorHasOrderedCreditsAndOriginalSearch() throws {
        let surface = SpotifySurface(searches: [song.query], rows: [collaboration])
        let track = try song.exact(XCTUnwrap(surface.matches(song)))
        XCTAssertEqual(track.creditedNames, ["Fox, Kite & Co", song.artist])
        XCTAssertEqual(track.credits.map(\.id), ["a", "b"].map { String(repeating: $0, count: 22) })
        XCTAssertEqual(track.artist, "Fox, Kite & Co")
        let primary = MusicRequest(service: .spotify, title: song.title, artist: track.artist)
        XCTAssertNil(surface.matches(primary))
        try song.revalidateSpotify(track, in: surface.matches(song))
        XCTAssertThrowsError(try primary.revalidateSpotify(track, in: surface.matches(primary)))
        XCTAssertTrue(primary.matches(track))
        for fragment in ["Fox", "Kite & Co", "Club", "A/B", "Fox, Kite & Co, A/B Club"] {
            let other = MusicRequest(service: .spotify, title: song.title, artist: fragment)
            XCTAssertFalse(other.matches(track), fragment)
        }
    }

    func testRejectAmbiguousAndIncompleteLinkedRows() throws {
        let first = collaboration[1]
        let second = collaboration[2]
        let tooMany = (0..<8).map { artistLink("Artist \($0)", String($0)) }
        for row in [
            collaboration + [titleLink],
            collaboration + [first],
            collaboration + [artistLink("Another name", "a")],
            collaboration + [artistLink(" A/B  CLUB ", "c")],
            collaboration + [artistLink(" ", "c")],
            collaboration + [artistLink("Not\u{202E} visible", "c")],
            collaboration + [SpotifyLink(reference: .artist("bad"), label: "Other")],
            collaboration + [SpotifyLink(reference: .artist(trackID), label: "Other")],
            [titleLink, second] + tooMany,
            [titleLink, artistLink(song.artist + " Tribute", "c")],
            [SpotifyLink(reference: .track(trackID), label: song.title + " (Remix)"), first, second],
            [SpotifyLink(reference: .track(trackID), label: song.title + " (Cover)"), first, second],
        ] {
            XCTAssertEqual(try results([row]), [])
        }
        XCTAssertEqual(try results([[titleLink, first], [second]]), [])
        XCTAssertEqual(try results([collaboration, [titleLink, first]]), [])
        XCTAssertEqual(try results([collaboration, collaboration + [second]]), [])
    }

    func testRecordingAndAllLinkedIdentitiesMustSurviveReview() throws {
        let track = try song.exact(results([collaboration]))
        let other = SpotifyLink(reference: .track(String(trackID.reversed())), label: song.title)
        let first = collaboration[1]
        let second = collaboration[2]
        for changed in [
            [other, first, second],
            [titleLink, second, first],
            [titleLink, artistLink(first.label, "c"), second],
            [titleLink, first, artistLink(song.artist, "d")],
            [titleLink, artistLink("Other artist", "a"), second],
            [titleLink, second],
            collaboration + [artistLink("Third artist", "d")],
        ] {
            let replacement = try results([changed])
            XCTAssertEqual(replacement.count, 1)
            XCTAssertThrowsError(try song.revalidateSpotify(track, in: replacement))
            XCTAssertThrowsError(try song.exact([track] + replacement))
            XCTAssertThrowsError(try song.exact(results([collaboration, changed])))
        }
        XCTAssertThrowsError(try song.revalidateSpotify(track, in: nil))
    }

    func testOnlyApprovedPrimaryOrFullPlayerCreditConfirmsLinkedRecording() throws {
        let track = try song.exact(results([collaboration]))
        func report(_ artist: String) -> MusicTrack {
            MusicTrack(id: trackID, title: song.title, artist: artist)
        }
        XCTAssertTrue(song.confirmsPlayback(of: track, current: report("Fox, Kite & Co")))
        XCTAssertTrue(song.confirmsPlayback(of: track, current: report("FOX, Kite & Co, A/B Club")))
        for bad in [song.artist, "Fox", "A/B Club, Fox, Kite & Co", "Fox, Kite & Co, A/B Club, Other"] {
            XCTAssertFalse(song.confirmsPlayback(of: track, current: report(bad)), bad)
        }
        let otherID = MusicTrack(id: String(trackID.reversed()), title: song.title, artist: track.artist)
        let remix = MusicTrack(id: track.id, title: song.title + " (Remix)", artist: track.artist)
        let otherCredits = try song.exact(results([collaboration + [artistLink("Other", "c")]]))
        for other in [otherID, remix, otherCredits] {
            XCTAssertFalse(song.confirmsPlayback(of: track, current: other))
        }
    }

    func testUnlinkedAndAppleMusicResultsNeverInferCredits() throws {
        let track = try song.exact(results([collaboration]))
        let plain = MusicTrack(id: trackID, title: song.title, artist: song.artist)
        let joined = MusicTrack(
            id: trackID, title: song.title, artist: track.creditedNames.joined(separator: ", "))
        let apple = MusicRequest(service: .music, title: song.title, artist: song.artist)
        XCTAssertEqual(plain.creditedNames, [song.artist])
        XCTAssertFalse(apple.matches(track))
        XCTAssertFalse(apple.confirmsPlayback(of: track, current: joined))
        for request in [song, apple] {
            XCTAssertTrue(request.confirmsPlayback(of: plain, current: plain))
            XCTAssertFalse(request.matches(joined))
            XCTAssertFalse(request.confirmsPlayback(of: plain, current: joined))
            XCTAssertFalse(request.confirmsPlayback(of: joined, current: plain))
        }
        XCTAssertThrowsError(try song.revalidateSpotify(plain, in: [plain]))
    }

    private func code(_ value: String) -> UInt32 {
        value.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private func identity(_ service: MusicService) -> MusicIdentity {
        MusicIdentity(service: service, url: URL(fileURLWithPath: "/synthetic/Player.app"), pid: 0)
    }

    private func reply(_ payload: Descriptor? = nil) -> Descriptor {
        let result = Descriptor(
            eventClass: code("aevt"), eventID: code("ansr"), targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        if let payload { result.setParam(payload, forKeyword: keyDirectObject) }
        return result
    }

    private func field(_ object: Descriptor, _ keyword: Int) throws -> Descriptor {
        XCTAssertEqual(object.descriptorType, typeObjectSpecifier)
        return try XCTUnwrap(object.forKeyword(AEKeyword(keyword)))
    }

    func testSpotifyDescriptorAndStablePlayingSnapshot() throws {
        var sent = [UInt32]()
        let player = MusicEvents(identity(.spotify)) { [self] event in
            let direct = try XCTUnwrap(event.paramDescriptor(forKeyword: keyDirectObject))
            sent.append(event.eventID)
            if event.eventID == code("PCtx") {
                XCTAssertEqual(event.eventClass, code("spfy"))
                XCTAssertEqual(direct.stringValue, "spotify:track:" + trackID)
                return reply()
            }
            XCTAssertEqual(event.eventClass, code("core"))
            XCTAssertEqual(event.eventID, code("getd"))
            let property = try field(direct, keyAEKeyData).typeCodeValue
            if property == code("pPlS") { return reply(Descriptor(enumCode: code("kPSP"))) }
            let source = try field(direct, keyAEContainer)
            XCTAssertEqual(try field(source, keyAEKeyData).typeCodeValue, code("pTrk"))
            let value = try XCTUnwrap(
                [
                    code("ID  "): "spotify:track:" + trackID, code("pnam"): song.title,
                    code("pArt"): song.artist,
                ][property])
            return reply(Descriptor(string: value))
        }
        let track = MusicTrack(id: trackID, title: song.title, artist: song.artist)
        try player.play(track)
        XCTAssertEqual(try player.playing(), track)
        XCTAssertEqual(sent.filter { $0 == code("PCtx") }.count, 1)
        XCTAssertEqual(sent.filter { $0 == code("getd") }.count, 6)
        XCTAssertThrowsError(
            try player.play(MusicTrack(id: "invalid", title: song.title, artist: song.artist)))
    }

    func testPausedOrChangingTrackDoesNotVerify() throws {
        let paused = MusicEvents(identity(.spotify)) { [self] _ in
            reply(Descriptor(enumCode: code("kPSp")))
        }
        XCTAssertNil(try paused.playing())
        var reads = 0
        let changed = MusicEvents(identity(.spotify)) { [self] event in
            let direct = try XCTUnwrap(event.paramDescriptor(forKeyword: keyDirectObject))
            let property = try field(direct, keyAEKeyData).typeCodeValue
            if property == code("pPlS") { return reply(Descriptor(enumCode: code("kPSP"))) }
            if property == code("ID  ") {
                reads += 1
                return reply(Descriptor(string: reads == 1 ? trackID : String(trackID.reversed())))
            }
            return reply(Descriptor(string: "Synthetic title or artist"))
        }
        XCTAssertThrowsError(try changed.playing())
        XCTAssertEqual(reads, 2)
    }

    func testAppleMusicQueriesOnlyLibraryAndPlaysVerifiedReferenceOnce() throws {
        let request = MusicRequest(
            service: .music, title: "An \"unusual\" name", artist: "Synthetic Artist")
        let track = MusicTrack(id: "001122334455AABB", title: request.title, artist: request.artist)
        var plays = 0
        let player = MusicEvents(identity(.music)) { [self] event in
            let direct = try XCTUnwrap(event.paramDescriptor(forKeyword: keyDirectObject))
            switch event.eventID {
            case code("Srch"):
                XCTAssertEqual(event.eventClass, code("hook"))
                XCTAssertEqual(try field(direct, keyAEDesiredClass).typeCodeValue, code("cLiP"))
                XCTAssertEqual(try field(direct, keyAEKeyData).int32Value, 1)
                XCTAssertEqual(
                    event.paramDescriptor(forKeyword: code("pTrm"))?.stringValue, request.title)
                let result = Descriptor.record()
                result.setDescriptor(
                    Descriptor(typeCode: code("cTrk")), forKeyword: AEKeyword(keyAEDesiredClass))
                let list = Descriptor.list()
                list.insert(try XCTUnwrap(result.coerce(toDescriptorType: typeObjectSpecifier)), at: 1)
                return reply(list)
            case code("Play"):
                plays += 1
                XCTAssertEqual(event.eventClass, code("hook"))
                XCTAssertEqual(try field(direct, keyAEDesiredClass).typeCodeValue, code("cTrk"))
                XCTAssertEqual(event.paramDescriptor(forKeyword: code("POne"))?.booleanValue, true)
                return reply()
            default:
                XCTAssertEqual(event.eventID, code("getd"))
                let fieldName = try field(direct, keyAEKeyData).typeCodeValue
                let value = try XCTUnwrap(
                    [code("pPIS"): track.id, code("pnam"): track.title, code("pArt"): track.artist][
                        fieldName])
                return reply(Descriptor(string: value))
            }
        }
        XCTAssertEqual(try player.libraryMatches(request), [track])
        try player.verifyLibraryReference(track)
        try player.play(track)
        XCTAssertThrowsError(try player.play(track))
        XCTAssertEqual(plays, 1)
    }

    /// Read the public dictionaries only. Never resolve an active player, ask
    /// for Automation access, inspect a library, or invoke either application.
    func testInstalledScriptingDictionariesWhenAvailable() throws {
        for (path, terms) in [
            (
                "/Applications/Spotify.app/Contents/Resources/Spotify.sdef",
                ["spfyPCtx", "pTrk", "pPlS", "pnam", "pArt", "ID  ", "kPSP"]
            ),
            (
                "/System/Applications/Music.app/Contents/Resources/com.apple.Music.sdef",
                [
                    "hookSrch", "pTrm", "cLiP", "hookPlay", "POne", "pTrk", "pPlS", "pnam", "pArt",
                    "pPIS", "kPSP",
                ]
            ),
        ] {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let dictionary = try String(contentsOfFile: path, encoding: .utf8)
            for code in terms { XCTAssertTrue(dictionary.contains("code=\"\(code)\""), code) }
        }
    }
}
