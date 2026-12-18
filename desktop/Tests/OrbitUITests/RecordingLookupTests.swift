import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

@MainActor final class RecordingLookupTests: XCTestCase {
    private let request = MusicRequest(service: .spotify, title: "Night Market", artist: "Amber")
    private func row(_ id: Character, album: String, title: String = "Night Market")
        -> RecordingLookup.Candidate
    {
        .init(
            id: String(repeating: String(id), count: 22), title: title,
            credits: [
                .init(id: String(repeating: "d", count: 22), name: "Pine Hall"),
                .init(id: String(repeating: "e", count: 22), name: "Amber"),
            ], album: album, albumId: String(repeating: "b", count: 22))
    }

    func testCandidateIsBoundToFullCreditOrderAndRelease() async throws {
        let first = row("t", album: "First release")
        let other = row("u", album: "Live")
        let selected = try RecordingLookup.proposal([first, other], for: request)
        XCTAssertEqual(selected.id, first.id)
        XCTAssertEqual(selected.release?.name, first.album)
        XCTAssertEqual(selected.release?.alternatives, 1)
        XCTAssertEqual(selected.creditedNames, ["Pine Hall", "Amber"])
        XCTAssertNotEqual(try RecordingLookup.proposal([other, first], for: request), selected)
        XCTAssertNotEqual(
            try RecordingLookup.proposal([row("t", album: "Other"), other], for: request), selected)
        XCTAssertThrowsError(
            try request.exact([selected, try RecordingLookup.proposal([other], for: request)]))
    }

    func testRejectsUnrelatedOrUnsafeCandidates() async throws {
        let first = row("r", album: "First")
        for list in [
            [], [first, first], [row("r", album: "One", title: "Night Market (live)")],
            [row("a", album: "Bad\nname")], [row("e", album: "Same credit ID")],
            [row(":", album: "Invalid")],
        ] {
            XCTAssertThrowsError(try RecordingLookup.proposal(list, for: request))
        }
        let wrong = MusicRequest(service: .spotify, title: request.title, artist: "Pine")
        XCTAssertThrowsError(try RecordingLookup.proposal([first], for: wrong))
    }

    func testCatalogHonorsSiteAndLabelRestrictions() async throws {
        let studio = Studio(
            testDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString))
        XCTAssertTrue(RecordingLookup.eligible(in: studio))
        studio.preferences.sites = ["https://other.invalid"]
        XCTAssertFalse(RecordingLookup.eligible(in: studio))
        studio.preferences.sites = [RecordingLookup.origin]
        XCTAssertTrue(RecordingLookup.eligible(in: studio))
        var mask = MaskSet()
        mask.hidden = ["card"]
        studio.preferences.masks[RecordingLookup.origin] = mask
        XCTAssertFalse(RecordingLookup.eligible(in: studio))
        studio.preferences.masks = [:]
        studio.labels = ["CONFIDENTIAL"]
        XCTAssertFalse(RecordingLookup.eligible(in: studio))
        studio.labels = ["PUBLIC"]
        studio.preferences.excludedApps = [MusicService.spotify.bundle]
        XCTAssertFalse(RecordingLookup.eligible(in: studio))
    }

    #if DEBUG && ORBIT_ENGINE_TEST
        func testSignedOutCatalogThroughIPCWithoutPlayer() async throws {
            guard ProcessInfo.processInfo.environment["ORBIT_PUBLIC_CATALOG"] == "1" else {
                throw XCTSkip("Public Spotify lookup requires explicit opt-in.")
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let studio = Studio(testDirectory: root)
            studio.preferences.onboarded = true
            await studio.connect()
            do {
                guard studio.connection == .online else { throw UserIssue("Test engine unavailable") }
                let request = MusicRequest(service: .spotify, title: "Sprinter", artist: "Dave")
                let lookup = try XCTUnwrap(RecordingLookup(request, in: studio))
                let first = try await lookup.find(request) { try Task.checkCancellation() }
                XCTAssertTrue(request.matches(first))
                XCTAssertTrue(first.creditedNames.contains("Central Cee"))
                XCTAssertNotNil(first.release)
                let recheck = try await lookup.find(request) { try Task.checkCancellation() }
                XCTAssertEqual(first, recheck)
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
            } catch {
                await studio.shutdown()
                throw error
            }
            await studio.shutdown()
        }
    #endif
}
