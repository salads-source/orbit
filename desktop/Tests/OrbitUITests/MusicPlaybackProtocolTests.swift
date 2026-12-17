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
