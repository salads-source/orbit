import Foundation
import OrbitCore
import OrbitKeychain
import XCTest

@testable import OrbitUI

/// Routing ends at the normal provider review. No engine, site or provider
/// connection exists here. Even an accidental credential lookup fails the test.
private actor NoReadingCredentials: CredentialStore {
    func get(_ account: String) -> String? {
        XCTFail("Routing must not request credentials.")
        return nil
    }
    func save(_ key: String, account: String) { XCTFail("Unexpected credential save.") }
    func remove(account: String?) { XCTFail("Unexpected credential removal.") }
}

@MainActor final class AutomaticReadingRouteTests: XCTestCase {
    private func review(_ instruction: String, origin: String) async throws -> Studio {
        let app = Studio(
            testDirectory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
            credentials: CredentialSession(store: NoReadingCredentials()))
        app.preferences.onboarded = true
        app.preferences.startMode = .background
        app.preferences.openSitesInChrome = false
        app.preferences.sites = [origin]
        app.preferences.provider = .openai
        app.preferences.activeProfile.model = "test-only"
        app.preferences.activeProfile.approvedEndpoint = Profile().destination(.openai)
        app.preferences.localOnly = false
        app.connection = .online
        app.newAgent()
        app.environment.foreground = {
            XCTFail("A named website must not inspect the current app.")
            throw UserIssue("Unexpected foreground lookup.")
        }
        app.draft = instruction
        app.submit()
        for _ in 0..<100 where app.launching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(app.launching)
        XCTAssertNil(app.problem)
        XCTAssertNil(app.inquiry)
        XCTAssertNil(app.destinations)
        XCTAssertNil(app.activeCommand)
        XCTAssertTrue(app.snapshot.tasks.isEmpty)
        XCTAssertTrue(app.confirmRemote)
        return app
    }

    func testAutomaticOpenAIBookQuestionKeepsPathAndBothRequestedFacts() async throws {
        let origin = "https://www.gutenberg.org"
        let url = origin + "/ebooks/1342"
        let goal = "tell me the title and author of the book."
        let command = "Open \(url) and \(goal)"
        let app = try await review(command, origin: origin)
        let consent = try XCTUnwrap(app.pendingRemote)
        let route = try XCTUnwrap(consent.route)
        XCTAssertEqual(consent.draft, command)
        XCTAssertEqual(consent.target, "automatic")
        XCTAssertEqual(consent.mode, .background)
        XCTAssertEqual(consent.settings.provider, .openai)
        XCTAssertEqual(consent.endpoints, [Profile().destination(.openai)])
        XCTAssertNil(consent.followup)
        XCTAssertEqual(route.target, "web")
        XCTAssertEqual(route.mode, .autonomous)
        XCTAssertEqual(route.url, url)
        XCTAssertEqual(route.goal, goal)
        XCTAssertFalse(route.openOnly)
        XCTAssertFalse(route.openInChrome)
        XCTAssertNil(route.binding)
        XCTAssertNil(route.wwwAlias)
        let scope = try app.scope(route.target, route: route)
        XCTAssertEqual(scope, origin)
        XCTAssertEqual(app.policy(target: route.target, scope: scope).allowedOrigins, [origin])
        app.declineRemote()
    }

    func testEditingOnlyThePathInvalidatesTheReviewedCommand() async throws {
        let origin = "https://catalogue.example.test"
        let first = origin + "/Items/A-17"
        let goal = "tell me its title and publication date."
        let app = try await review("Open \(first) and \(goal)", origin: origin)
        XCTAssertEqual(app.pendingRemote?.route?.url, first)
        XCTAssertEqual(app.pendingRemote?.route?.goal, goal)
        app.draft = "Open \(origin)/Items/B-42 and \(goal)"
        app.submit(allowRemote: true)
        XCTAssertNil(app.pendingRemote)
        XCTAssertFalse(app.confirmRemote)
        XCTAssertTrue(app.problem?.contains("task changed") == true)
        XCTAssertFalse(app.launching)
        XCTAssertTrue(app.snapshot.tasks.isEmpty)
    }
}
