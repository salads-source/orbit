import OrbitCore
import SwiftUI
import XCTest

@testable import OrbitUI

@MainActor final class VendorUITests: XCTestCase {
    private func studio(_ kind: ProviderKind) -> Studio {
        let app = Studio(
            testDirectory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        app.preferences.provider = kind
        app.preferences.activeProfile.model = "synthetic"
        return app
    }

    func testInvalidEditsLeaveTheCompleteStoredProfileUntouched() throws {
        let app = studio(.ollama)
        var form = ModelDraft()
        form.context = "1024"
        form.seed = "17"
        form.thinking = .named
        form.namedLevel = "light"
        form.input = "0.5"
        form.output = "1"
        form.cost = "0.25"
        try app.applyVendorDraft(form, for: .ollama)
        let saved = app.preferences
        XCTAssertEqual(saved.maxCostUsd, 0.25)
        XCTAssertEqual(saved.activeProfile.options?.seed, 17)
        XCTAssertEqual(saved.activeProfile.options?.numCtx, 1024)
        XCTAssertEqual(saved.activeProfile.options?.think, .level("light"))
        XCTAssertThrowsError(try app.applyVendorDraft(form, for: .openrouter))
        for invalid in ["invalid", "0", "NaN", "1e900", "-1", "100001"] {
            form.cost = invalid
            XCTAssertThrowsError(try app.applyVendorDraft(form, for: .ollama))
            XCTAssertEqual(app.preferences, saved)
        }
        form.cost = ""
        form.context = "3.5"
        XCTAssertThrowsError(try app.applyVendorDraft(form, for: .ollama))
        form.context = ""
        form.output = "NaN"
        XCTAssertThrowsError(try app.applyVendorDraft(form, for: .ollama))
        XCTAssertEqual(saved, app.preferences)
        try app.applyVendorDraft(ModelDraft(cost: saved.maxCostUsd), for: .ollama)
        XCTAssertNil(app.preferences.activeProfile.options)
        XCTAssertNil(app.preferences.activeProfile.inputUsdPerMillion)
        XCTAssertEqual(app.preferences.maxCostUsd, 0.25)
    }

    func testChangingRoutingOrBudgetInvalidatesPendingRemoteConsent() throws {
        let app = studio(.openrouter)
        app.connection = .online
        app.preferences.localOnly = false
        app.preferences.activeProfile.approvedEndpoint = Profile().destination(.openrouter)
        app.draft = "Read the synthetic view"
        app.submit()
        XCTAssertTrue(app.confirmRemote)
        var form = ModelDraft()
        form.hosts = "fixture-a, fixture-b"
        form.route = .price
        try app.applyVendorDraft(form, for: .openrouter)
        XCTAssertNil(app.preferences.activeProfile.approvedEndpoint)
        XCTAssertEqual(app.preferences.activeProfile.options?.only, ["fixture-a", "fixture-b"])
        app.submit(allowRemote: true)
        XCTAssertNil(app.pendingRemote)
        XCTAssertFalse(app.launching)
        app.preferences.activeProfile.approvedEndpoint = Profile().destination(.openrouter)
        app.submit()
        XCTAssertTrue(app.confirmRemote)
        form.input = "0.25"
        form.output = "0.50"
        form.cost = "0.75"
        try app.applyVendorDraft(form, for: .openrouter)
        app.submit(allowRemote: true)
        XCTAssertNil(app.pendingRemote)
        XCTAssertFalse(app.launching)
        XCTAssertNotNil(app.preferences.activeProfile.approvedEndpoint)
    }

    #if ORBIT_VENDOR_UI_TEST
        /// Render only this test's own synthetic settings view at the minimum settings-pane width.
        func testExpandedSettingsFitInLightAndDarkMode() async throws {
            _ = NSApplication.shared
            let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appending(
                    path: "build/ui-check")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for kind in ProviderKind.allCases where kind != .mock && kind != .apple {
                let app = studio(kind)
                app.preferences.maxCostUsd = 0.5
                app.preferences.activeProfile.inputUsdPerMillion = 0.25
                app.preferences.activeProfile.outputUsdPerMillion = 1.5
                for dark in [false, true] {
                    let pane = VendorOptions(studio: app, expanded: true)
                        .frame(width: 480)
                        .padding(12)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let view = NSHostingView(rootView: pane)
                    let window = NSWindow(
                        contentRect: NSRect(x: 0, y: 0, width: 504, height: 600), styleMask: .borderless,
                        backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.contentView = view
                    try await Task.sleep(for: .milliseconds(60))
                    let size = view.fittingSize
                    XCTAssertEqual(size.width, 504, accuracy: 1)
                    XCTAssertGreaterThan(size.height, 180)
                    XCTAssertLessThan(size.height, 600)
                    window.setContentSize(size)
                    view.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    let filename = "vendor-" + kind.rawValue + (dark ? "-dark.png" : "-light.png")
                    try data.write(to: root.appending(path: filename), options: .atomic)
                    window.contentView = nil
                }
            }
        }
    #endif
}
