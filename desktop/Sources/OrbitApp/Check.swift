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
            studio.pickingDisplays = true
            try await settle()
            guard let scope = windows.command.attachedSheet else {
                throw UserIssue("The read-only display picker did not open")
            }
            try await render(scope, "display-access", output)
            studio.pickingDisplays = false
            try await settle()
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
            try await studio.checkLibrary(in: temporary)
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
            try await liveCheck(output)
            studio.preferences.appearance = .light
            studio.settings(.models)
            try await render(windows.settings, "models", output)
            studio.preferences.provider = .openai
            try await render(windows.settings, "model-provider", output)
            studio.preferences.provider = .apple
            try await render(windows.settings, "model-apple", output)
            studio.preferences.provider = .mock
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
                "Native UI check passed: onboarding, empty workspace, command bar, synthetic partial and final transcripts, Return key, local text check, workflow replay, reversible files, image and semantic masks, live preview, settings, two Escape presses and rearm."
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
        let label = Brand.name + " command bar"
        guard window.accessibilityTitle() == label || root.accessibilityLabel() == label,
            window.firstResponder is NSTextView
        else {
            throw UserIssue("The floating command bar has no accessible title or text focus.")
        }
        print("Command window accessibility title and instruction keyboard focus verified.")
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
        studio.savePrivacy("demo", maskSet: set)
        for _ in 0..<80 {
            if studio.snapshot.tasks.allSatisfy({ $0.target != "demo" || $0.preview == nil }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard studio.problem == nil, studio.commandAgent?.id == masked.id,
            studio.commandAgent?.preview == nil,
            studio.snapshot.tasks.allSatisfy({ $0.target != "demo" || $0.preview == nil })
        else {
            throw UserIssue("A completed preview survived a privacy policy change.")
        }
        studio.status = nil
        print("Vision OCR, black search pixels, hidden elements and preview retirement verified.")
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(250))
    }

    private func liveCheck(_ output: URL) async throws {
        // A remote selection must not cause a preview to touch its profile or network.
        studio.preferences.provider = .openai
        studio.submit(livePreview: true)
        for _ in 0..<220 {
            if let live = studio.commandAgent, live.livePreview == true,
                live.metrics["preview_samples"]?.double ?? 0 >= 2
            {
                break
            }
            if let issue = studio.problem { throw UserIssue(issue) }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let task = studio.commandAgent, task.livePreview == true, task.mode == .guide,
            task.state == .waitingForEvent, task.provider == "mock",
            task.metrics["llm_calls"]?.double == 0,
            task.metrics["preview_samples"]?.double ?? 0 >= 2,
            let view = RenderedPreview(task),
            !view.elements.contains(where: { ["search", "submit", "secret"].contains($0.id) }),
            task.preview?["image"]?.string != nil
        else { throw UserIssue("Missing or unfiltered live preview.") }
        try await render(windows.workspace, "live-preview", output)
        studio.preferences.shareImage = false
        for _ in 0..<100 {
            if studio.commandAgent?.state == .paused { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard studio.commandAgent?.state == .paused, studio.commandAgent?.preview == nil else {
            throw UserIssue("Turning off images left a live observation in memory.")
        }
        studio.control(.resume, task.id)
        for _ in 0..<120 {
            if studio.commandAgent?.preview != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let textOnly = studio.commandAgent, textOnly.id == task.id,
            textOnly.preview != nil, textOnly.preview?["image"] == nil
        else {
            throw UserIssue("Resumed live preview retained image access.")
        }
        studio.control(.cancel, task.id)
        for _ in 0..<100 {
            if studio.commandAgent?.state.isTerminal == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard
            studio.snapshot.tasks.contains(where: {
                $0.id == task.id && $0.state.isTerminal && $0.preview == nil
            })
        else { throw UserIssue("Live preview was not cleared when cancelled.") }
        studio.preferences.provider = .mock
        print("Live preview sampled twice without inference and released its observation.")
    }

    private func waitForTask(mode: Mode) async throws {
        for _ in 0..<150 {
            if let issue = studio.problem { throw UserIssue(issue) }
            if let task = studio.commandAgent, task.mode == mode, task.state == .paused {
                throw UserIssue("Task paused: " + task.summary)
            }
            if let task = studio.commandAgent, task.mode == mode, task.state.isTerminal {
                guard task.state == .completed, task.preview != nil else {
                    throw UserIssue("Task failed: " + task.summary)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let current = studio.commandAgent?.state.rawValue ?? "none"
        throw UserIssue(
            "No terminal task in 15 s (\(mode.rawValue), current \(current), connection \(studio.connection.rawValue), \(studio.status ?? "no status"))"
        )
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
