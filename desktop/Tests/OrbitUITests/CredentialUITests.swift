import OrbitCore
import OrbitKeychain
import SwiftUI
import XCTest

@testable import OrbitUI

private actor ReadCounter: CredentialStore {
    private(set) var reads = [String]()
    func get(_ account: String) -> String? {
        reads.append(account)
        return "synthetic-test-value"
    }
    func save(_ key: String, account: String) { XCTFail("Unexpected save") }
    func remove(account: String?) { XCTFail("Unexpected removal") }
}

@MainActor final class CredentialUITests: XCTestCase {
    private func synthetic(_ store: ReadCounter) -> Studio {
        let studio = Studio(
            testDirectory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
            credentials: CredentialSession(store: store))
        studio.preferences.provider = .openai
        studio.preferences.activeProfile.model = "synthetic"
        studio.preferences.activeProfile.approvedEndpoint = Profile().destination(.openai)
        studio.preferences.localOnly = false
        return studio
    }

    private func request(_ app: Studio, offline: Bool = false, current: Bool = true)
        async throws -> Start
    {
        try await ProviderAccess.configure(
            Start(goal: "Synthetic instruction", policy: Policy(shareImage: app.preferences.shareImage)),
            settings: app.preferences, offline: offline, credentials: app.credentials
        ) { current }
    }

    func testOneReadForBothRolesEvenWithoutReuseAndNoSecretInPreferences() async throws {
        let store = ReadCounter()
        let app = synthetic(store)
        app.preferences.decision = .openai
        let configuration = try await request(app)
        XCTAssertEqual(configuration.provider.apiKey, "synthetic-test-value")
        XCTAssertEqual(configuration.decision?.apiKey, configuration.provider.apiKey)
        let reads = await store.reads
        XCTAssertEqual(reads, [app.preferences.activeProfile.account(.openai)])
        XCTAssertEqual(app.credentials.retainedCount, 0)
        let first = try PreferencesArchive.encode(app.preferences)
        app.credentials.reuseEnabled = true
        _ = try await request(app)
        _ = try await request(app)
        let total = await store.reads
        XCTAssertEqual(total.count, 2)
        XCTAssertEqual(app.credentials.retainedCount, 1)
        let archive = try PreferencesArchive.encode(app.preferences)
        XCTAssertEqual(try PreferencesArchive.decode(first), try PreferencesArchive.decode(archive))
        XCTAssertNil(archive.range(of: Data("synthetic-test-value".utf8)))
        XCTAssertNil(archive.range(of: Data("reuseEnabled".utf8)))
        XCTAssertFalse(synthetic(store).credentials.reuseEnabled)
        app.lockCredentials()
    }

    func testOfflineInvalidOrStaleRequestsDoNotReadAnyCredentials() async throws {
        let store = ReadCounter()
        let app = synthetic(store)
        app.preferences.decision = .anthropic
        let preview = try await request(app, offline: true)
        XCTAssertEqual(preview.provider.kind, .mock)
        XCTAssertNil(preview.decision)
        do {
            _ = try await request(app)
            XCTFail("Unconfigured decision model")
        } catch is UserIssue {}
        app.preferences.decision = nil
        do {
            _ = try await request(app, current: false)
            XCTFail("Expired consent")
        } catch is CancellationError {}
        app.preferences.shareImage = true
        do {
            _ = try await request(app)
            XCTFail("Text-only provider cannot receive images")
        } catch is UserIssue {}
        app.preferences.shareImage = false
        app.preferences.maxCostUsd = 0.25
        do {
            _ = try await request(app)
            XCTFail("Missing prices")
        } catch is UserIssue {}
        app.preferences.maxCostUsd = nil
        app.preferences.activeProfile.model = ""
        do {
            _ = try await request(app)
            XCTFail("Missing model identifier")
        } catch is UserIssue {}
        app.preferences.provider = .mock
        _ = try await request(app)
        let reads = await store.reads
        XCTAssertTrue(reads.isEmpty)
    }

    func testAuthenticatedLoopbackProxyRemainsScopedToConfiguredEndpoint() async throws {
        let store = ReadCounter()
        let app = synthetic(store)
        app.preferences.provider = .compatible
        app.preferences.localOnly = true
        app.preferences.activeProfile.model = "local"
        app.preferences.activeProfile.endpoint = "http://127.0.0.1:8123/v1"
        app.credentials.reuseEnabled = true
        let old = try await request(app)
        XCTAssertFalse(old.provider.allowRemote)
        XCTAssertEqual(old.provider.apiKey, "synthetic-test-value")
        app.preferences.activeProfile.endpoint = "http://127.0.0.1:8124/v1"
        XCTAssertEqual(app.credentials.retainedCount, 0)
        _ = try await request(app)
        let distinct = await store.reads
        XCTAssertEqual(Set(distinct).count, 2)
        app.preferences.provider = .mock
        XCTAssertEqual(app.credentials.retainedCount, 0)
        app.lockCredentials()
    }

    func testLockStopAndShutdownDiscardSessionAndPendingApprovals() async throws {
        let app = synthetic(ReadCounter())
        app.credentials.reuseEnabled = true
        _ = try await request(app)
        app.pendingRemote = CommandScope(app)
        app.confirmRemote = true
        app.lockCredentials()
        XCTAssertNil(app.pendingRemote)
        XCTAssertFalse(app.confirmRemote)
        XCTAssertFalse(app.credentials.reuseEnabled)
        XCTAssertEqual(app.credentials.retainedCount, 0)
        app.credentials.reuseEnabled = true
        _ = try await request(app)
        app.emergencyStop()
        XCTAssertFalse(app.credentials.reuseEnabled)
        XCTAssertEqual(app.credentials.retainedCount, 0)
        let other = synthetic(ReadCounter())
        other.credentials.reuseEnabled = true
        _ = try await request(other)
        await other.shutdown()
        XCTAssertFalse(other.credentials.reuseEnabled)
        XCTAssertEqual(other.credentials.retainedCount, 0)
    }

    #if ORBIT_VENDOR_UI_TEST
        /// Snapshot only SwiftUI's own synthetic Models view, never the desktop or other windows.
        func testModelsFitsAtMinimumSettingsWidth() async throws {
            _ = NSApplication.shared
            for dark in [false, true] {
                let app = synthetic(ReadCounter())
                if dark {
                    app.credentials.reuseEnabled = true
                    _ = try await request(app)
                }
                let pane = ModelEditor(studio: app)
                    .frame(width: 480).padding(12)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, dark ? .dark : .light)
                let view = NSHostingView(rootView: pane)
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 504, height: 640),
                    styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = view
                try await Task.sleep(for: .milliseconds(80))
                let size = view.fittingSize
                XCTAssertEqual(size.width, 504, accuracy: 1)
                XCTAssertGreaterThan(size.height, 350)
                XCTAssertLessThan(size.height, 790)
                window.setContentSize(size)
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let root = URL(filePath: #filePath).deletingLastPathComponent()
                    .deletingLastPathComponent().deletingLastPathComponent().appending(path: ".build")
                try data.write(to: root.appending(path: dark ? "key-dark.png" : "key-light.png"))
                app.lockCredentials()
                window.contentView = nil
            }
        }
    #endif
}
