import AppKit
import Foundation
import OrbitCore
import OrbitUI
import SwiftUI

/// Optional local smoke test. Uses its own private data directory and only renders our own content views.
/// Never requests system permissions, uses a Keychain item or examines another application's windows.
@MainActor extension OrbitApp {
    var checkRoot: URL {
        guard testDirectory != nil else { return studio.config.projectRoot }
        if let explicit = ProcessInfo.processInfo.environment["ORBIT_CHECK_ROOT"],
            explicit.hasPrefix("/")
        {
            return URL(fileURLWithPath: explicit)
        }
        if studio.config.bundled { return FileManager.default.temporaryDirectory }
        return studio.config.projectRoot
    }

    func checkUI(_ temporary: URL) async {
        let output = checkRoot.appendingPathComponent("build/ui-check")
        var code: Int32 = 1
        do {
            try FileManager.default.createDirectory(
                at: temporary, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            studio.preferences.appearance = .light
            windows.show(.onboarding)
            await studio.connect()
            guard studio.connection == .online else {
                throw UserIssue(studio.problem ?? "No local engine")
            }
            try await render(windows.onboarding, "welcome", output)
            for step in 1...7 {
                studio.setupStep = step
                try await settle()
                if step == 4 { try await render(windows.onboarding, "permissions", output) }
            }
            studio.preferences.onboarded = true
            windows.show(.workspace)
            try await render(windows.workspace, "empty", output)
            windows.show(.command)
            studio.preferences.sendDictation = true
            studio.testTranscript("Search for", final: false)
            guard studio.activeCommand == nil, studio.draft.isEmpty, !studio.launching else {
                throw UserIssue("A partial transcript dispatched work")
            }
            studio.draft = "Search for Orbit"
            try await settle()
            windows.fit(windows.command, position: true)
            try await render(windows.command, "command", output)
            try inspectCommand(windows.command)
            windows.show(.dismissCommand)
            studio.draft = ""
            studio.testTranscript("Search for Orbit", final: true)
            try await waitForTask(mode: .dryRun)
            windows.show(.command)
            studio.mode = .autonomous
            studio.showVerification = true
            studio.verifyText = "Results for Orbit"
            studio.draft = "Search for Orbit"
            try await settle()
            windows.fit(windows.command, position: true)
            try await render(windows.command, "command-verify", output)
            guard
                let enter = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0.8,
                    windowNumber: windows.command.windowNumber, context: nil,
                    characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)
            else { throw UserIssue("Could not construct a synthetic Return") }
            NSApp.sendEvent(enter)
            try await waitForTask(mode: .autonomous)
            guard studio.verifyText.isEmpty, !studio.showVerification,
                studio.commandAgent?.summary.contains("Results for Orbit") == true
            else { throw UserIssue("Final text verification failed") }
            windows.show(.dismissCommand)
            try await render(windows.workspace, "agents-light", output)
            studio.preferences.appearance = .dark
            try await render(windows.workspace, "agents-dark", output)
            for page in [Destination.privacy, .browser, .library, .diagnostics] {
                studio.page = page
                try await render(windows.workspace, page.rawValue.lowercased(), output)
            }
            studio.page = .library
            studio.libraryTab = 1
            try await render(windows.workspace, "sharing", output)
            studio.libraryTab = 2
            try await render(windows.workspace, "files", output)
            studio.libraryTab = 0
            try await privacyCheck(output)
            studio.preferences.appearance = .light
            studio.settings(.models)
            try await render(windows.settings, "models", output)
            studio.setting = .voice
            try await render(windows.settings, "voice", output)
            studio.setting = .privacy
            try await render(windows.settings, "privacy-settings", output)
            studio.preferences.appearance = .dark
            try await render(windows.settings, "privacy-settings-dark", output)
            studio.preferences.appearance = .light
            windows.settings.orderOut(nil)
            shortcuts.start()
            for timestamp in [1.0, 1.2] {
                guard
                    let event = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: timestamp, windowNumber: windows.workspace.windowNumber, context: nil,
                        characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
                        keyCode: 53)
                else { throw UserIssue("Could not construct a local Escape event") }
                NSApp.sendEvent(event)
            }
            guard studio.emergency else { throw UserIssue("The native Escape latch did not fire") }
            shortcuts.stop()
            try await settle()
            let halted = try await studio.client.snapshot()
            guard halted.stopped else { throw UserIssue("Emergency stop did not reach engine") }
            try await render(windows.workspace, "stopped", output)
            studio.resetStop()
            try await settle()
            guard !studio.emergency else { throw UserIssue("Unable to rearm") }
            print(
                "Native UI check passed: onboarding, empty workspace, command bar, synthetic partial and final transcripts, isolated demos, image and semantic masks, settings, two Escape presses and rearm."
            )
            code = 0
        } catch {
            print("UI check failed: \(error.localizedDescription)")
        }
        await studio.shutdown()
        for _ in 0..<100 where FileManager.default.fileExists(atPath: studio.config.socketPath) {
            try? await Task.sleep(for: .milliseconds(25))
        }
        try? FileManager.default.removeItem(at: temporary)
        exit(code)
    }

    // Query the app's own accessibility objects directly. This never examines other windows.
    private func inspectCommand(_ window: NSWindow) throws {
        guard let root = window.contentView else { throw UserIssue("Command bar unavailable") }
        var pending: [Any] = [root]
        var labels = Set<String>()
        var remaining = 250
        while remaining > 0, let next = pending.popLast() {
            remaining -= 1
            guard let node = next as? any NSAccessibilityProtocol else { continue }
            if let label = node.accessibilityLabel() { labels.insert(label) }
            if let title = node.accessibilityTitle() { labels.insert(title) }
            pending.append(contentsOf: node.accessibilityChildren() ?? [])
        }
        print("Local command labels", labels.sorted(), "Text focus", window.firstResponder is NSTextView)
    }

    private func privacyCheck(_ output: URL) async throws {
        guard let current = studio.commandAgent, let initial = RenderedPreview(current),
            let search = initial.elements.first(where: { $0.id == "search" })?.bounds,
            let view = current.preview
        else { throw UserIssue("Missing initial search fixture") }
        var set = MaskSet()
        set.rectangles = [search]
        set.referenceWidth = view["width"]?.double
        set.referenceHeight = view["height"]?.double
        set.hidden = ["submit", "secret"]
        studio.preferences.masks["demo"] = set
        studio.preferences.shareImage = true
        studio.submit(localPreview: true)
        try await waitForTask(mode: .dryRun)
        guard let masked = studio.commandAgent, let observation = RenderedPreview(masked),
            !observation.elements.contains(where: {
                ["search", "submit", "secret"].contains($0.id) || $0.text.contains("RESTRICTED-CANARY")
            }),
            let encoded = masked.preview?["image"]?.string,
            let bytes = Data(base64Encoded: encoded), let bitmap = NSBitmapImageRep(data: bytes),
            let scale = masked.preview?["scale"]?.double,
            let pixel = bitmap.colorAt(x: Int(search.cg.midX * scale), y: Int(search.cg.midY * scale))?
                .usingColorSpace(.deviceRGB),
            pixel.alphaComponent == 1, pixel.redComponent == 0, pixel.greenComponent == 0,
            pixel.blueComponent == 0
        else { throw UserIssue("Semantic or pixel masking failed") }
        try await render(windows.workspace, "masked", output)
        let editor = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 862, height: 574),
            styleMask: [.titled], backing: .buffered, defer: false)
        editor.isReleasedWhenClosed = false
        editor.contentView = NSHostingView(
            rootView: MaskEditor(studio: studio, scope: "demo", preview: observation))
        editor.center()
        editor.orderFront(nil)
        try await render(editor, "mask-editor", output)
        editor.orderOut(nil)
        print("Vision OCR, black search pixels, hidden search and submit controls verified.")
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(250))
    }

    private func waitForTask(mode: Mode) async throws {
        for _ in 0..<150 {
            if let issue = studio.problem { throw UserIssue(issue) }
            if let task = studio.commandAgent, task.mode == mode, task.state.isTerminal {
                guard task.state == .completed, task.preview != nil else {
                    throw UserIssue("Task failed: " + task.summary)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw UserIssue("No terminal task in 15 s")
    }

    private func render(_ window: NSWindow, _ name: String, _ output: URL) async throws {
        try await settle()
        guard let view = window.contentView, window.isVisible, view.bounds.width > 180,
            view.bounds.height > 60
        else { throw UserIssue("Invalid layout for \(name)") }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { throw UserIssue("Could not allocate bitmap") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw UserIssue("Could not encode \(name)")
        }
        try png.write(to: output.appendingPathComponent(name + ".png"), options: .atomic)
        print("\(name) \(Int(view.bounds.width)) × \(Int(view.bounds.height)) pt")
    }
}
