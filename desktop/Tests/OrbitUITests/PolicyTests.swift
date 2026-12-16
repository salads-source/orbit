import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

@MainActor final class PolicyTests: XCTestCase {
    func testUnannouncedGrantSurvivesEarlierSnapshotThenExpires() async throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        let start = Start(
            goal: "Read", provider: Provider(kind: .apple), policy: Policy(shareImage: true))
        studio.registerWorkspace("sample", scope: "demo", request: start)
        studio.apply(Snapshot())
        XCTAssertTrue(studio.awaitingSnapshot.contains("sample"))
        XCTAssertEqual(studio.runPolicy["sample"], start.policy)
        XCTAssertEqual(studio.localRoles["sample"], [.planner])
        let completed = """
            {"id":"sample","goal":"Read","mode":"dry_run","target":"demo","state":"COMPLETED",
            "provider":"apple","summary":"Done","created_at":1,"updated_at":2,
            "priority":5,"history":[],"metrics":{}}
            """
        let agent = try Wire.decode(Agent.self, Data(completed.utf8))
        studio.apply(Snapshot(tasks: [agent]))
        XCTAssertTrue(studio.awaitingSnapshot.isEmpty)
        XCTAssertNil(studio.runPolicy["sample"])
        XCTAssertNil(studio.localRoles["sample"])
        // A fast terminal event can arrive before the start reply.
        studio.registerWorkspace("sample", scope: "demo", request: start)
        XCTAssertNil(studio.runPolicy["sample"])
        XCTAssertNil(studio.localRoles["sample"])
        XCTAssertEqual(studio.activeScopes["sample"], "demo")
        studio.registerWorkspace("another", scope: "demo", request: start)
        await studio.shutdown()
        XCTAssertTrue(studio.awaitingSnapshot.isEmpty)
        XCTAssertTrue(studio.runPolicy.isEmpty)
        XCTAssertTrue(studio.activeScopes.isEmpty)
        XCTAssertTrue(studio.localRoles.isEmpty)
    }

    func testPolicyEditsAtSettingsBoundary() {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        let revision = studio.policyRevision
        studio.preferences.shareImage = true
        XCTAssertEqual(studio.policyRevision, revision)
        studio.preferences.shareImage = false
        XCTAssertEqual(studio.policyRevision, revision + 1)
        studio.preferences.categories.remove("email")
        XCTAssertEqual(studio.policyRevision, revision + 2)
        studio.customPatterns = "Synthetic Marker"
        XCTAssertEqual(studio.policyRevision, revision + 3)
    }

    func testRestrictionChangeInvalidatesPendingGrantsAndResetsExternalConsent() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        let message = """
            {"tasks":[],"bindings":[{"id":"b","origin":"https://fixture.test","tab_id":1,"window_id":2}],
            "browser_connected":true,"stopped":false,"max_concurrency":2}
            """
        studio.snapshot = try Wire.decode(Snapshot.self, Data(message.utf8))
        XCTAssertEqual(try studio.scope("chrome:b"), "https://fixture.test")
        let revision = studio.policyRevision
        studio.preferences.excludedApps.insert("com.google.Chrome.beta")
        XCTAssertGreaterThan(studio.policyRevision, revision)
        XCTAssertThrowsError(try studio.scope("chrome:b"))
        studio.preferences.excludedApps = []
        studio.preferences.sites = ["https://unrelated.test"]
        XCTAssertThrowsError(try studio.scope("chrome:b"))
        studio.preferences.localOnly = false
        studio.externalLabels = ["PUBLIC", "PERSONAL"]
        studio.preferences.localOnly = true
        XCTAssertEqual(studio.externalLabels, ["PUBLIC"])
    }

    func testAllowedScopesAreNarrowed() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        studio.address = "https://Example.test:443/report"
        XCTAssertEqual(try studio.scope("web"), "https://example.test")
        studio.preferences.sites = ["https://fixture.test"]
        XCTAssertThrowsError(try studio.scope("web"))
        XCTAssertThrowsError(try studio.scope("chrome:unassigned"))
        XCTAssertThrowsError(try studio.scope("native:org.orbit.fixture"))
        studio.nativeApp = "org.orbit.fixture"
        XCTAssertEqual(try studio.scope("native:org.orbit.fixture"), "native:org.orbit.fixture")
        studio.preferences.excludedApps.insert("org.orbit.fixture")
        XCTAssertThrowsError(try studio.scope("native:org.orbit.fixture"))
    }

    func testLocalOnlyAndDestinationApprovals() throws {
        var profile = Profile()
        profile.model = "synthetic"
        XCTAssertThrowsError(try profile.configuration(.openai, key: "test", localOnly: false))
        profile.approvedEndpoint = profile.destination(.openai)
        XCTAssertThrowsError(try profile.configuration(.openai, key: "test", localOnly: true))
        let approved = try profile.configuration(.openai, key: "test", localOnly: false)
        XCTAssertTrue(approved.allowRemote)
        let oldAccount = profile.account(.openai)
        profile.endpoint = "https://fixture.test/v1"
        XCTAssertThrowsError(try profile.configuration(.openai, key: "test", localOnly: false))
        XCTAssertNotEqual(profile.account(.openai), oldAccount)
        profile.endpoint = "http://127.0.0.1:11434"
        XCTAssertFalse(try profile.configuration(.ollama, key: nil, localOnly: true).allowRemote)
    }

    func testRejectsCredentialURLs() {
        for invalid in [
            "https://a:b@fixture.test", "http://fixture.test", "https://fixture.test?q=a",
            "https://fixture.test/#fragment", "http://localhost.example:11434", "file:///tmp/test",
        ] {
            XCTAssertFalse(Profile.validEndpoint(invalid))
        }
    }

    func testSafetyDefaultsAndPolicy() throws {
        let studio = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        XCTAssertFalse(studio.canDispatch)
        XCTAssertTrue(studio.preferences.localOnly)
        XCTAssertEqual(studio.preferences.provider, .mock)
        var masks = MaskSet()
        masks.hidden = ["hide-me"]
        masks.rectangles = [Rect(x: 0, y: 1, width: 3, height: 4)]
        studio.savePrivacy("demo", maskSet: masks)
        let policy = studio.policy(target: "demo", scope: "demo")
        XCTAssertEqual(policy.allowedTargets, ["demo"])
        XCTAssertEqual(policy.hiddenIds, masks.hidden)
        XCTAssertEqual(policy.masks, masks.rectangles)
        XCTAssertFalse(policy.shareImage)
        XCTAssertEqual(studio.policy(target: "web", scope: "https://fixture.test").hiddenIds, [])
    }
}
