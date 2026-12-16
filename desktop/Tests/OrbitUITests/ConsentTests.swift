import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

@MainActor final class ConsentTests: XCTestCase {
    func testRemoteConsentBoundToDataPolicyAndModel() {
        let app = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        app.connection = .online
        app.preferences.localOnly = false
        app.preferences.provider = .openai
        app.preferences.decision = .gemini
        app.draft = "Synthetic read"
        app.submit()
        XCTAssertTrue(app.confirmRemote)
        XCTAssertFalse(app.launching)
        XCTAssertEqual(app.remoteRecipients.count, 2)
        app.preferences.shareImage = true
        app.submit(allowRemote: true)
        XCTAssertFalse(app.launching)
        XCTAssertNil(app.pendingRemote)
        app.submit()
        app.preferences.profiles[.gemini] = Profile()
        app.submit(allowRemote: true)
        XCTAssertFalse(app.launching)
        XCTAssertNil(app.pendingRemote)
        app.submit()
        app.draft = "Another instruction"
        app.submit(allowRemote: true)
        XCTAssertFalse(app.launching)
        XCTAssertNil(app.pendingRemote)
    }

    func testDamagedPreferencesBlockGrants() throws {
        let app = Studio(testDirectory: URL(fileURLWithPath: "/tmp"))
        app.connection = .online
        app.damagedPreferences = true
        XCTAssertFalse(app.canDispatch)
        XCTAssertThrowsError(try app.scope("demo"))
    }
}
