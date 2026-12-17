import AppKit
import ApplicationServices
import OrbitCore
import XCTest

@testable import OrbitAccessibility
@testable import OrbitUI

/// No NSWorkspace inspection, real AX access, screen recording, microphone
/// or remote endpoint. The optional child test injects only synthetic pixels.
@MainActor final class LiveObservationTests: XCTestCase {
    @MainActor private final class Fixture {
        let studio: Studio
        var bundle = "test.Paint"
        var window = 1
        var selection: WindowChoice?
        var accessible = true
        var screen = false
        var throwOnImage = false
        var stallCapture = false
        var stallFilter = false
        var pending: CheckedContinuation<Void, Never>?
        var opened: [String] = []
        var requests: [Bool] = []
        var revocations = 0
        var samples: [WindowSample] = []
        var ended: [String] = []
        var image: String?
        var hiddenPresent = true
        var caption = "Meadow"
        var replies = 0
        var wrongWindow = false
        var webArea = false
        var filterFails = false
        let hidden = Rect(x: 12, y: 12, width: 96, height: 22)

        init(directory: URL = FileManager.default.temporaryDirectory) {
            studio = Studio(testDirectory: directory)
            studio.preferences.onboarded = true
            studio.target = "automatic"
            studio.environment.foreground = { [weak self] in
                guard let bundle = self?.bundle, !bundle.isEmpty else { throw UserIssue("Missing") }
                return CommandApp(
                    name: bundle, bundle: bundle, url: directory.appending(path: "Synthetic.app"),
                    pid: 100)
            }
        }

        func release() {
            pending?.resume()
            pending = nil
        }

        func capture(realFilter: Bool = false) -> LiveWindowCapture {
            var capture = LiveWindowCapture()
            capture.authorized = { [self] _ in accessible }
            capture.screenAccess = { [self] in screen }
            capture.webHandlers = { ["test.OtherHandler"] }
            capture.open = { [self] _, target, _ in
                let number = window
                opened.append(target.bundle)
                return WindowReader(
                    matchesFocus: { [self] in window == number },
                    observe: { [self] images in
                        requests.append(images)
                        if images && throwOnImage { throw UserIssue("Synthetic capture withheld") }
                        let raw = frame(app: target.bundle, number: number, images: images)
                        if stallCapture {
                            stallCapture = false
                            await withCheckedContinuation { pending = $0 }
                        }
                        return raw
                    },
                    revoke: { [self] in revocations += 1 }, window: selection)
            }
            let filter = capture.filter
            capture.filter = { [self] client, sample in
                samples.append(sample)
                if stallFilter {
                    stallFilter = false
                    await withCheckedContinuation { pending = $0 }
                }
                if filterFails { throw UserIssue("MUST-NOT-DISPLAY") }
                replies += 1
                if realFilter { return try await filter(client, sample) }
                let raw = sample.raw
                return FilteredWindow(
                    observationId: "sample-\(replies)", source: raw.source, origin: "",
                    generation: raw.generation, width: raw.width, height: raw.height,
                    elements: [
                        .init(
                            id: "heading", role: "AXStaticText",
                            text: "Filtered " + raw.elements[0].text, bounds: nil)
                    ],
                    maskedRegions: [hidden], labels: ["PUBLIC"],
                    image: raw.image == nil ? nil : "filtered-image")
            }
            let end = capture.end
            capture.end = { [self] client, session in
                if realFilter { await end(client, session) }
                ended.append(session)
            }
            return capture
        }

        func frame(app: String, number: Int, images: Bool) -> RawView {
            var rows = [
                Element(
                    id: "heading", role: "AXStaticText", text: caption,
                    bounds: Rect(x: 145, y: 10, width: 96, height: 25)),
                Element(
                    id: "mail", role: "AXStaticText", text: "plant@office.invalid",
                    bounds: Rect(x: 12, y: 66, width: 96, height: 24)),
            ]
            if hiddenPresent {
                rows.append(
                    Element(id: "secret", role: "AXTextField", text: "MUST-NOT-DISPLAY", bounds: hidden))
            }
            if webArea { rows.append(Element(id: "website", role: "AXWebArea", text: "Embedded page")) }
            return RawView(
                target: "native:" + (wrongWindow ? "test.Unrelated" : app), generation: 0,
                fingerprint: "fixture-\(number)", width: 256, height: 112, scale: 1, origin: "",
                elements: rows, image: images ? image : nil, source: "accessibility",
                recognition: images ? OCRResult(ocrComplete: true, ocr: rows) : .unavailable)
        }

        func begin(images: Bool = false) -> LiveObservation {
            studio.connection = .online
            let live = LiveObservation(capture: capture())
            live.start(studio, includeImage: images)
            return live
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw UserIssue("Timed out waiting for the synthetic window transition.")
    }

    func testReadOnlyFilteredSamplesDeduplicateWhileTyping() async throws {
        let f = Fixture()
        f.screen = true
        f.studio.preferences.shareImage = true
        f.studio.preferences.provider = .openai
        f.studio.labels = ["PUBLIC", "PERSONAL"]
        f.studio.customPatterns = "SensitiveWord"
        var mask = MaskSet()
        mask.hidden = ["secret"]
        f.studio.preferences.masks["native:test.Paint"] = mask
        let live = f.begin()
        defer { live.stop() }
        try await wait { live.preview != nil }
        let first = try XCTUnwrap(live.preview)
        XCTAssertEqual(first.elements.map(\.text), ["Filtered Meadow"])
        XCTAssertNil(first.image)
        XCTAssertEqual(first.regions, [f.hidden])
        let packet = try XCTUnwrap(f.samples.first)
        XCTAssertEqual(packet.policy.hiddenIds, ["secret"])
        XCTAssertEqual(packet.policy.patterns, ["SensitiveWord"])
        XCTAssertEqual(packet.labels, ["PUBLIC", "PERSONAL"])
        XCTAssertFalse(packet.policy.shareImage)
        let encoded = try JSONSerialization.jsonObject(with: Wire.encode(packet)) as? [String: Any]
        XCTAssertEqual(Set(try XCTUnwrap(encoded).keys), ["raw", "policy", "labels", "session_id"])
        f.studio.draft = "An unsent thought"
        try await wait { f.replies == 2 }
        XCTAssertEqual(live.preview?.id, first.id)
        f.caption = "Mountains"
        try await wait { live.preview?.id != first.id }
        XCTAssertEqual(live.preview?.elements.first?.text, "Filtered Mountains")
        XCTAssertTrue(f.requests.allSatisfy { !$0 })
        XCTAssertTrue(f.samples.allSatisfy { $0.sessionId == packet.sessionId })
        XCTAssertTrue(f.studio.snapshot.tasks.isEmpty)
        XCTAssertNil(f.studio.activeCommand)
        live.stop()
        try await wait { f.ended == [packet.sessionId] }
        XCTAssertFalse(live.active)
        XCTAssertNil(live.preview)
    }

    func testUnknownRestrictedAndBrowserWindowsNeverOpen() async throws {
        for bundle in [
            "", "test.OtherHandler", "com.google.Chrome", "com.apple.Safari",
            "com.apple.keychainaccess", "com.apple.SecurityAgent", "com.apple.Passwords",
            "com.apple.Terminal", "com.googlecode.iTerm2", "org.orbit.local",
            "test.Excluded", "test/invalid", "test.MaskedDisplay",
        ] {
            let f = Fixture()
            f.bundle = bundle
            f.studio.preferences.excludedApps = ["test.excluded"]
            if bundle == "test.MaskedDisplay" {
                var mask = MaskSet()
                mask.rectangles = [f.hidden]
                f.studio.preferences.masks["display:all"] = mask
            }
            let live = f.begin()
            defer { live.stop() }
            try await wait { live.status != "Checking the front window" }
            XCTAssertTrue(f.opened.isEmpty, bundle)
            XCTAssertTrue(f.requests.isEmpty, bundle)
            XCTAssertTrue(f.samples.isEmpty)
            XCTAssertNil(live.preview)
        }
    }

    func testSpeechRequiresBoundAndFilteredDocumentAndDiscardsItOnChange() async throws {
        let f = Fixture()
        var selected = WindowChoice(
            id: UUID(), title: "Document", owner: getpid(),
            window: AXUIElementCreateApplication(getpid()))
        // A local preview without a document identity cannot anchor a command.
        f.selection = selected
        let live = f.begin()
        defer { live.stop() }
        try await wait { live.preview != nil }
        XCTAssertNil(live.speechWindow)
        selected.identityDigest = WindowChoice.digest(
            document: "synthetic:original", title: "Journal", identifier: "editor")
        f.selection = selected
        f.stallFilter = true
        f.window += 1
        try await wait { f.pending != nil }
        XCTAssertNil(live.speechWindow)
        f.release()
        try await wait { live.speechWindow?.matchesDocument(selected) == true }
        let original = try XCTUnwrap(live.speechWindow)
        selected.identityDigest = WindowChoice.digest(
            document: "synthetic:replacement", title: "Journal", identifier: "editor")
        f.selection = selected
        f.window += 1
        try await wait { live.speechWindow?.matchesDocument(selected) == true }
        XCTAssertTrue(original.matches(selected))
        XCTAssertFalse(original.matchesDocument(selected))
        XCTAssertEqual(f.revocations, 2)
        XCTAssertTrue(f.studio.snapshot.tasks.isEmpty)
        live.stop()
        XCTAssertNil(live.speechWindow)
    }

    func testSwitchToTerminalRetiresWindowWithoutTextOrImageCapture() async throws {
        let f = Fixture()
        f.screen = true
        f.image = "synthetic"
        let live = f.begin(images: true)
        defer { live.stop() }
        try await wait { live.preview?.image != nil }
        f.bundle = "COM.APPLE.TERMINAL"
        f.studio.foregroundChanged()
        try await wait { f.revocations == 1 && live.status != "Checking the front window" }
        XCTAssertNil(live.preview)
        XCTAssertNil(live.speechWindow)
        XCTAssertEqual(f.opened, ["test.Paint"])
        XCTAssertTrue(f.samples.allSatisfy { $0.raw.target == "native:test.Paint" })
        f.bundle = "test.Other"
        f.studio.foregroundChanged()
        try await wait { live.preview?.app == "test.Other" }
        XCTAssertEqual(f.opened, ["test.Paint", "test.Other"])
    }

    func testOnlyAutomaticHasForegroundAuthority() async throws {
        let f = Fixture()
        f.studio.target = "demo"
        let live = f.begin()
        defer { live.stop() }
        XCTAssertFalse(live.active)
        XCTAssertTrue(f.opened.isEmpty)
        f.studio.target = "automatic"
        live.start(f.studio)
        try await wait { live.preview != nil }
        f.studio.target = "web"
        try await wait { !live.active }
        XCTAssertNil(live.preview)
        XCTAssertEqual(f.revocations, 1)
    }

    func testFocusSwitchDiscardsSuspendedReadAndDoesNotFollowDuringAction() async throws {
        let f = Fixture()
        f.stallCapture = true
        let live = f.begin()
        defer { live.stop(); f.release() }
        try await wait { f.pending != nil }
        f.studio.launching = true
        f.bundle = "test.Second"
        f.studio.foregroundChanged()
        try await wait { f.revocations == 1 }
        f.release()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(f.samples.isEmpty)
        XCTAssertNil(live.preview)
        XCTAssertEqual(f.opened, ["test.Paint"])
        f.studio.launching = false
        try await wait { live.preview?.app == "test.Second" }
        XCTAssertEqual(f.samples.first?.raw.target, "native:test.Second")
        f.bundle = "com.apple.Safari"
        f.studio.foregroundChanged()
        try await wait { live.preview == nil && f.revocations == 2 }
        XCTAssertEqual(f.opened, ["test.Paint", "test.Second"])
    }

    func testSameAppWindowSwitchWhileFilteringRetiresOldReceipt() async throws {
        let f = Fixture()
        f.stallFilter = true
        let live = f.begin()
        defer { live.stop(); f.release() }
        try await wait { f.pending != nil }
        f.window += 1
        f.caption = "New canvas"
        f.release()
        try await wait { f.revocations == 1 }
        XCTAssertNil(live.preview)
        try await wait { live.preview != nil }
        XCTAssertEqual(live.preview?.elements.first?.text, "Filtered New canvas")
        XCTAssertNotEqual(f.samples.first?.sessionId, f.samples.last?.sessionId)
        XCTAssertEqual(f.ended.first, f.samples.first?.sessionId)
    }

    func testSessionRestartCannotOverlapOrPublishOldRead() async throws {
        let f = Fixture()
        f.stallCapture = true
        let live = f.begin()
        defer { live.stop(); f.release() }
        try await wait { f.pending != nil }
        f.caption = "New session"
        live.stop()
        live.start(f.studio)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(f.opened.count, 1)
        XCTAssertNil(live.preview)
        f.release()
        try await wait { live.preview != nil }
        XCTAssertEqual(f.opened.count, 2)
        XCTAssertEqual(f.samples.count, 1)
        XCTAssertEqual(live.preview?.elements.first?.text, "Filtered New session")
    }

    func testAgentExecutionAndDecisionBlockForegroundReassignment() async throws {
        let f = Fixture()
        let live = f.begin()
        defer { live.stop() }
        try await wait { live.preview != nil }
        let task: [String: Any] = [
            "id": "live-task", "target": "web", "mode": "autonomous", "goal": "View the sample",
            "state": "EXECUTING", "provider": "mock", "summary": "Reading", "priority": 5,
            "created_at": 1000, "updated_at": 1001, "history": [], "metrics": [:],
        ]
        let agent = try Wire.decode(Agent.self, JSONSerialization.data(withJSONObject: task))
        f.studio.activeCommand = agent.id
        f.studio.snapshot = Snapshot(tasks: [agent])
        try await wait { live.preview == nil && f.revocations == 1 }
        f.bundle = "test.Second"
        f.studio.foregroundChanged()
        f.studio.confirmRemote = true
        f.studio.activeCommand = nil
        f.studio.snapshot = Snapshot()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(f.opened, ["test.Paint"])
        f.studio.confirmRemote = false
        try await wait { live.preview?.app == "test.Second" }
    }

    func testStopRevocationAndPolicyChangesRetireDelayedReplies() async throws {
        for change in 0...5 {
            let f = Fixture()
            f.stallFilter = true
            let live = f.begin()
            defer { live.stop(); f.release() }
            try await wait { f.pending != nil }
            switch change {
            case 0: live.stop()
            case 1: f.studio.emergency = true
            case 2: f.studio.preferences.excludedApps.insert(f.bundle)
            case 3: f.studio.commandSession = UUID()
            case 4: f.studio.connection = .offline
            default: f.studio.labels = ["PUBLIC", "FINANCIAL"]
            }
            try await wait { !live.active && f.revocations == 1 }
            f.release()
            try await wait { f.replies == 1 }
            XCTAssertNil(live.preview)
            XCTAssertEqual(f.opened.count, 1)
        }
    }

    func testMissingAccessAndScreenCaptureFallback() async throws {
        let f = Fixture()
        f.accessible = false
        let live = f.begin(images: true)
        defer { live.stop() }
        XCTAssertFalse(live.active)
        XCTAssertTrue(f.opened.isEmpty)
        f.accessible = true
        live.start(f.studio, includeImage: true)
        try await wait { live.preview != nil }
        XCTAssertEqual(f.requests, [false])
        f.screen = true
        f.throwOnImage = true
        live.start(f.studio, includeImage: true)
        try await wait { live.preview != nil }
        XCTAssertEqual(f.requests, [false, true, false])
        XCTAssertNil(live.preview?.image)
        f.accessible = false
        try await wait { !live.active }
        XCTAssertNil(live.preview)
    }

    func testImageGrantWithdrawnWhileFilteringCannotPublishPixels() async throws {
        let f = Fixture()
        f.screen = true
        f.image = "synthetic"
        f.stallFilter = true
        let live = f.begin(images: true)
        defer { live.stop(); f.release() }
        try await wait { f.pending != nil }
        f.screen = false
        f.release()
        try await wait { live.preview != nil }
        XCTAssertEqual(f.requests, [true, false])
        XCTAssertNil(live.preview?.image)
        XCTAssertNotEqual(f.samples.first?.sessionId, f.samples.last?.sessionId)
        XCTAssertEqual(f.samples.last?.policy.shareImage, false)
    }

    func testTargetMismatchOrPrivacyFailureNeverShowsRawText() async throws {
        let f = Fixture()
        f.wrongWindow = true
        let live = f.begin()
        defer { live.stop() }
        try await wait { f.revocations == 1 }
        XCTAssertTrue(f.samples.isEmpty)
        f.wrongWindow = false
        f.filterFails = true
        try await wait { !f.samples.isEmpty }
        XCTAssertNil(live.preview)
        XCTAssertFalse(live.status.contains("MUST-NOT-DISPLAY"))
        XCTAssertEqual(f.requests, [false, false])
    }

    func testEmbeddedWebContentIsWithheldBeforeIPC() async throws {
        let f = Fixture()
        f.webArea = true
        let live = f.begin()
        defer { live.stop() }
        try await wait { f.revocations == 1 }
        XCTAssertTrue(f.samples.isEmpty)
        XCTAssertNil(live.preview)
        XCTAssertTrue(live.status.contains("Browser"))
    }

    func testReplyCannotExpandImageLabelOrElementAuthority() throws {
        let f = Fixture()
        let raw = f.frame(app: f.bundle, number: 1, images: false)
        let sample = WindowSample(
            sessionId: UUID().uuidString.lowercased(), raw: raw, policy: Policy(hiddenIds: ["secret"]),
            labels: ["PUBLIC"])
        func reply(
            id: String = "heading", label: String = "PUBLIC", image: String? = nil,
            generation: Int = 0
        ) -> FilteredWindow {
            FilteredWindow(
                observationId: "one", source: raw.source, origin: "", generation: generation,
                width: raw.width, height: raw.height,
                elements: [.init(id: id, role: "AXStaticText", text: "Sample", bounds: nil)],
                maskedRegions: [f.hidden], labels: [label], image: image)
        }
        XCTAssertNoThrow(try reply().preview(of: sample, app: f.bundle))
        for invalid in [
            reply(id: "secret"), reply(id: "absent"), reply(label: "PERSONAL"),
            reply(image: "extra"), reply(generation: 2),
        ] {
            XCTAssertThrowsError(try invalid.preview(of: sample, app: f.bundle))
        }
    }

    #if ORBIT_ENGINE_TEST
        func testChildFiltersSemanticsAndPixelsWithoutAnAgent() async throws {
            let root = URL(filePath: "/private/tmp/orbit-live-preview-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let f = Fixture(directory: root)
            var mask = MaskSet()
            mask.hidden = ["secret"]
            f.studio.preferences.masks["native:test.Paint"] = mask
            f.studio.preferences.provider = .openai
            f.screen = true
            let blank = try XCTUnwrap(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 112,
                    bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            memset(try XCTUnwrap(blank.bitmapData), 255, blank.bytesPerRow * blank.pixelsHigh)
            f.image = try XCTUnwrap(blank.representation(using: .png, properties: [:]))
                .base64EncodedString()
            let live = LiveObservation(capture: f.capture(realFilter: true))
            await f.studio.connect()
            do {
                guard f.studio.connection == .online else { throw UserIssue("No local child engine") }
                live.start(f.studio, includeImage: true)
                try await wait { live.preview != nil || live.status.contains("hidden") }
                let result = try XCTUnwrap(live.preview, live.status)
                XCTAssertEqual(result.elements.map(\.text), ["Meadow"])
                XCTAssertTrue(result.regions.contains(f.hidden))
                let png = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(result.image)))
                let output = try XCTUnwrap(NSBitmapImageRep(data: png))
                let masked = try XCTUnwrap(output.colorAt(x: 45, y: 18)?.usingColorSpace(.deviceRGB))
                let clear = try XCTUnwrap(output.colorAt(x: 160, y: 18)?.usingColorSpace(.deviceRGB))
                XCTAssertEqual(masked.redComponent + masked.greenComponent + masked.blueComponent, 0)
                XCTAssertEqual(masked.alphaComponent, 1)
                XCTAssertEqual(clear.redComponent, 1)
                // Failure to relocate a previously masked element hides the
                // entire old preview as well as the new image and semantics.
                f.hiddenPresent = false
                try await wait { live.preview == nil && live.status.contains("hidden") }
                XCTAssertTrue(f.requests.allSatisfy { $0 })
                live.stop()
                try await wait { f.ended.count == 1 }
                let snapshot = try await f.studio.client.snapshot()
                XCTAssertTrue(snapshot.tasks.isEmpty)
                XCTAssertTrue(snapshot.bindings.isEmpty)
                await f.studio.shutdown()
            } catch {
                live.stop()
                await f.studio.shutdown()
                throw error
            }
        }
    #endif
}
