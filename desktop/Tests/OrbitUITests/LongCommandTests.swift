#if ORBIT_VENDOR_UI_TEST
    import AppKit
    import OrbitCore
    import SwiftUI
    import XCTest

    @testable import OrbitUI

    /// Every editor event goes directly to Orbit's hidden, synthetic panel.
    @MainActor final class LongCommandTests: XCTestCase {
        private let request =
            "Check my email inbox, then visit https://museum.example.org and read its opening hours."

        private func fixture() -> (Studio, NSPanel) {
            _ = NSApplication.shared
            let studio = Studio(testDirectory: FileManager.default.temporaryDirectory)
            studio.preferences.provider = .apple
            studio.preferences.localOnly = true
            studio.preferences.sendDictation = false
            studio.connection = .online
            studio.mode = .background
            studio.target = "automatic"
            studio.environment.foreground = {
                XCTFail("Never access the foreground in an editor test")
                throw UserIssue("No foreground")
            }
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 646, height: 240),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            var bar = CommandBar(studio)
            bar.fieldEditor = { [weak panel] in panel?.firstResponder as? NSTextView }
            let host = NSHostingView(
                rootView: bar.background(Color(nsColor: .windowBackgroundColor)))
            host.sizingOptions = .intrinsicContentSize
            panel.contentView = host
            return (studio, panel)
        }

        private func fit(_ window: NSPanel, render: String? = nil) async throws -> CGFloat {
            try await Task.sleep(for: .milliseconds(65))
            let view = try XCTUnwrap(window.contentView)
            view.layoutSubtreeIfNeeded()
            let size = view.fittingSize
            window.setContentSize(size)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(size.width, 646, accuracy: 1)
            XCTAssertLessThan(size.height, 550)
            if let render, ProcessInfo.processInfo.environment["ORBIT_LONG_UI_RENDERS"] == "1" {
                // A hidden panel selects its initial text. Leave the request
                // unhighlighted only while capturing this synthetic image.
                if let editor = window.firstResponder as? NSTextView {
                    editor.setSelectedRange(NSRange(location: 0, length: 0))
                }
                view.layoutSubtreeIfNeeded()
                let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                let folder = URL(filePath: #filePath).deletingLastPathComponent()
                    .deletingLastPathComponent()
                    .deletingLastPathComponent().appending(path: ".build/long-ui")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try png.write(to: folder.appending(path: "\(render).png"), options: .atomic)
            }
            return size.height
        }

        func testCommandResizesForTypingAndDictationThenStopsAtThreeLines() async throws {
            let (studio, panel) = fixture()
            defer { panel.contentView = nil }
            var resizes = 0
            studio.present = { if case .resizeCommand = $0 { resizes += 1 } }
            studio.draft = "Read the display"
            let single = try await fit(panel, render: "single")
            resizes = 0
            studio.draft = request
            let two = try await fit(panel, render: "wrapped")
            XCTAssertGreaterThan(two, single + 8)
            XCTAssertGreaterThan(resizes, 0)
            studio.draft = request + " Finally, open Calculator to check today's total."
            let three = try await fit(panel, render: "three")
            XCTAssertGreaterThan(three, two + 10)
            studio.draft = String(repeating: request + " ", count: 18)
            let capped = try await fit(panel, render: "capped")
            XCTAssertEqual(three, capped, accuracy: 1)
            studio.draft = ""
            let shrunk = try await fit(panel)
            XCTAssertEqual(shrunk, single, accuracy: 1)
            studio.testTranscript(request, final: true)
            XCTAssertEqual(studio.draft, request)
            let dictated = try await fit(panel, render: "dictated")
            XCTAssertGreaterThanOrEqual(dictated, two)
            XCTAssertNil(studio.inquiry)
            XCTAssertTrue(studio.snapshot.tasks.isEmpty)
        }

        func testReviewPreservesTheWrappedInstruction() async throws {
            for dark in [false, true] {
                let (studio, panel) = fixture()
                defer { panel.contentView = nil }
                panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                studio.draft = request
                let review = LocalInquiry(studio: studio, request: request)
                review.configure(
                    try TaskOutline(
                        steps: [
                            GoalStep(
                                tool: .application, target: "Mail",
                                instruction: "Check your email inbox."),
                            GoalStep(
                                tool: .website, target: "https://museum.example.org",
                                instruction: "Read its opening hours."),
                        ], userText: request))
                studio.inquiry = review
                let height = try await fit(panel, render: dark ? "proposal-dark" : "proposal-light")
                XCTAssertGreaterThan(height, 310)
                XCTAssertEqual(studio.draft, request)
            }
        }

        func testReturnShiftReturnCompositionAndTabInTheNativeEditor() async throws {
            let (studio, panel) = fixture()
            defer { panel.contentView = nil }
            studio.mode = .dryRun
            studio.showVerification = true
            studio.draft = "Open https://museum.example.org"
            _ = try await fit(panel)
            func input(_ view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.isEditable { return field }
                for child in view.subviews {
                    if let match = input(child) { return match }
                }
                return nil
            }
            let field = try XCTUnwrap(input(try XCTUnwrap(panel.contentView)))
            XCTAssertTrue(panel.makeFirstResponder(field))
            let editor = try XCTUnwrap(panel.firstResponder as? NSTextView)
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            func press(_ modifiers: NSEvent.ModifierFlags, tab: Bool = false, repeating: Bool = false)
                async throws
            {
                let key = tab ? "\t" : "\r"
                let event = try XCTUnwrap(
                    NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: modifiers,
                        timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                        characters: key, charactersIgnoringModifiers: key, isARepeat: repeating,
                        keyCode: tab ? 48 : 36))
                XCTAssertTrue(event.window === panel)
                panel.sendEvent(event)
                try await Task.sleep(for: .milliseconds(50))
            }
            try await press(.shift)
            XCTAssertNil(studio.routePreview)
            XCTAssertTrue(studio.draft.hasSuffix("\n"))
            editor.setMarkedText(
                " ", selectedRange: NSRange(location: 1, length: 0),
                replacementRange: editor.selectedRange())
            XCTAssertTrue(editor.hasMarkedText())
            try await press([])
            XCTAssertNil(studio.routePreview)
            if editor.hasMarkedText() { editor.unmarkText() }
            try await press([], repeating: true)
            XCTAssertNil(studio.routePreview)
            try await press([])
            XCTAssertTrue(studio.routePreview?.contains("museum.example.org") == true)
            XCTAssertTrue(studio.snapshot.tasks.isEmpty)
            studio.routePreview = nil
            try await press([], tab: true)
            XCTAssertNil(studio.routePreview)
            XCTAssertNil(field.currentEditor())
        }
    }
#endif
