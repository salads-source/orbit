#if ORBIT_VENDOR_UI_TEST
    import SwiftUI
    import XCTest
    @testable import OrbitUI

    @MainActor final class ScrollSettingsTests: XCTestCase {
        func testScrollSettingsFitInLightAndDarkMode() async throws {
            _ = NSApplication.shared
            let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appending(
                    path: "build/ui-check")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let studio = Studio(testDirectory: root.appending(path: UUID().uuidString))
            studio.setting = .permissions
            for dark in [false, true] {
                studio.preferences.quickScroll = dark
                studio.preferences.plannerScroll = dark
                let pane = SettingsPanel(studio)
                    .frame(width: 720, height: 524)
                    .environment(\.colorScheme, dark ? .dark : .light)
                let view = NSHostingView(rootView: pane)
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 720, height: 524), styleMask: .borderless,
                    backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = view
                try await Task.sleep(for: .milliseconds(80))
                view.layoutSubtreeIfNeeded()
                XCTAssertEqual(view.fittingSize.width, 720, accuracy: 1)
                XCTAssertEqual(view.fittingSize.height, 524, accuracy: 1)
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let target = root.appending(path: dark ? "scroll-dark.png" : "scroll-light.png")
                try data.write(to: target, options: .atomic)
                window.contentView = nil
            }
        }
    }
#endif
