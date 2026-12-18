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
                try await changeSetupStep(to: step)
                if step == 1 {
                    try await changeSetupStep(to: 0)
                    try await changeSetupStep(to: 1)
                }
                if step == 4 { try await render(windows.onboarding, "permissions", output) }
                if step == 5 { try await render(windows.onboarding, "setup-chrome", output) }
            }
            try await finishSetup(skipping: false)
            guard studio.snapshot.tasks.isEmpty else { throw UserIssue("Onboarding launched a task.") }
            try await render(windows.command, "automatic", output)
            // Draft only. No application lookup, window selection or launch.
            studio.draft = "In Paper Studio, type Cedar into Search then click Find"
            try await settle()
            guard studio.automaticAppHint == "Requested · Paper Studio",
                studio.activeCommand == nil, !studio.launching
            else { throw UserIssue("The local destination hint did not match the draft.") }
            try await render(windows.command, "automatic-named", output)
            studio.draft = ""
            // Use only text and synthesized views inside the test process.
            // Real microphone, capture and network permissions stay untouched.
            studio.preferences.liveStartup = .init(
                listen: false, window: false, image: false, lookup: false)
            try await settle()
            try press("live.offer", in: windows.command)
            try await settle()
            try await render(windows.command, "live-setup", output)
            try press("live.begin", in: windows.command)
            try await settle()
            guard studio.liveActive, studio.mode == .background, !studio.microphoneActive else {
                throw UserIssue("The text-only Live session did not start safely.")
            }
            try await render(windows.command, "live-command", output)
            try await inspectLiveActivity("live-activity-empty", in: output)
            try await studio.checkLiveReceipts(in: temporary)
            try await settle()
            try await inspectLiveActivity("live-activity", in: output)
            try await checkEndLive()
            studio.preferences.appearance = .dark
            try await settle()
            try press("live.offer", in: windows.command)
            try await settle()
            try await render(windows.command, "live-setup-dark", output)
            try press("live.begin", in: windows.command)
            try await settle()
            guard studio.liveActive, studio.mode == .background, !studio.microphoneActive else {
                throw UserIssue("The Live session wasn't active in Dark Mode.")
            }
            try await render(windows.command, "live-command-dark", output)
            try await studio.checkLiveReceipts(in: temporary)
            try await settle()
            try await inspectLiveActivity("live-activity-dark", in: output)
            try await checkEndLive()
            studio.preferences.liveStartup = nil
            try await render(windows.command, "automatic-dark", output)
            studio.draft = "Hey, can you open chess.com and play a game?"
            studio.submit()
            guard studio.routePreview?.contains("https://chess.com") == true,
                studio.activeCommand == nil, !studio.launching, !studio.confirmRemote
            else {
                throw UserIssue("A Dry run must preview a new site without opening it.")
            }
            try await settle()
            try await render(windows.command, "automatic-dry", output)
            studio.preferences.appearance = .light
            studio.open(.agents)
            try await settle()
            try await render(windows.workspace, "empty", output)
            try useStatusMenu("New Agent")
            guard windows.command.isVisible else {
                throw UserIssue("New Agent did not open the command bar.")
            }
            studio.target = "demo"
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
            try await inspectAttribution(.mock, name: "controller-demo", output: output)
            try await render(windows.workspace, "agents-light", output)
            studio.preferences.appearance = .dark
            try await render(windows.workspace, "agents-dark", output)
            try await studio.checkLibrary(in: temporary)
            try await inspectAttribution(.workflow, name: "controller-workflow", output: output)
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
            // Return to the last page to exercise the demo button after verifying
            // that finishing initial setup itself never launches a task.
            windows.show(.onboarding)
            try await settle()
            let beforePreview = studio.activeCommand
            try press("setup.preview", in: windows.onboarding)
            try await waitForTask(mode: .dryRun, after: beforePreview)
            guard studio.demoID == studio.activeCommand, studio.commandAgent?.provider == "mock",
                studio.commandAgent?.history.isEmpty == true
            else {
                throw UserIssue("The onboarding preview dispatched a change.")
            }
            try await settle()
            let previous = studio.activeCommand
            try press("setup.run", in: windows.onboarding)
            try await waitForTask(mode: .autonomous, after: previous)
            guard studio.demoID == studio.activeCommand, studio.commandAgent?.provider == "mock",
                studio.commandAgent?.summary == "Results for Orbit"
            else {
                throw UserIssue("Onboarding demo failed.")
            }
            try await render(windows.onboarding, "onboarding-demo", output)
            guard let demo = studio.demoID, studio.activeCommand == demo else {
                throw UserIssue("No active demo before skipping setup.")
            }
            try await changeSetupStep(to: 6)
            try await finishSetup(skipping: true)
            guard studio.demoID == demo else { throw UserIssue("Skipping setup replaced the demo.") }
            print("Setup controls passed including Back, Continue, Open, preview, offline run and Skip.")
            // The privacy walkthrough deliberately returns to the synthetic
            // target. The production bar never selects it implicitly.
            studio.open(.agents)
            studio.target = "demo"
            studio.activeCommand = demo
            studio.selected = demo
            try await settle()
            if CommandLine.arguments.contains("--check-local-planner") {
                try await checkLocalPlanner(output)
            }
            try await privacyCheck(output)
            try await liveCheck(output)
            studio.preferences.appearance = .light
            try useStatusMenu("Settings…")
            guard windows.settings.isVisible, studio.setting == .general else {
                throw UserIssue("The menu did not open General settings.")
            }
            studio.setting = .models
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

    private func finishSetup(skipping: Bool) async throws {
        let window = windows.onboarding
        let step = skipping ? 6 : 7
        guard studio.isTesting, studio.setupStep == step, window.isVisible,
            !windows.command.isVisible, window.attachedSheet == nil
        else { throw UserIssue("Unexpected state before finishing setup at step \(step).") }
        if skipping {
            try await pressSkipSetup()
        } else {
            try press("setup.continue", in: window)
        }
        // AppKit dispatch can complete on a later turn. Never retry the press.
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline, studio.setupStep == step,
            window.isVisible || !windows.command.isVisible
        {
            try await Task.sleep(for: .milliseconds(25))
        }
        try await settle()
        guard studio.setupStep == step, studio.preferences.onboarded, !window.isVisible,
            windows.command.isVisible, studio.target == "automatic", studio.activeCommand == nil
        else {
            throw UserIssue(
                "Setup did not finish from step \(step) (step \(studio.setupStep), onboarded \(studio.preferences.onboarded), setup visible \(window.isVisible), command visible \(windows.command.isVisible), automatic \(studio.target == "automatic"), task cleared \(studio.activeCommand == nil))."
            )
        }
    }

    /// On the demo page SwiftUI removes Skip, then mounts it again after
    /// Back. A borderless button may lose the first mouse event when the
    /// test app is inactive. Hit-test its measured position and perform a
    /// real AppKit click without taking focus or sending global events.
    private func pressSkipSetup() async throws {
        let window = windows.onboarding
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            guard studio.isTesting, studio.setupStep == 6, window.isVisible,
                window.attachedSheet == nil, let root = window.contentView,
                let parent = root.superview
            else { throw UserIssue("Setup changed before pressing Skip.") }
            root.layoutSubtreeIfNeeded()
            root.displayIfNeeded()
            if let skip = studio.setupBounds["setup.skip"], !skip.isEmpty,
                skip.width < 280, skip.height < 60,
                let back = studio.setupBounds["setup.back"],
                let next = studio.setupBounds["setup.continue"],
                skip.minX >= back.maxX, skip.maxX <= next.minX,
                abs(skip.midY - back.midY) < 1, abs(skip.midY - next.midY) < 1
            {
                let rect = NSRect(
                    x: skip.minX, y: window.frame.height - skip.maxY,
                    width: skip.width, height: skip.height)
                let point = NSPoint(x: rect.midX, y: rect.midY)
                if root.convert(root.visibleRect, to: nil).contains(rect),
                    let button = root.hitTest(parent.convert(point, from: nil)) as? NSButton,
                    button.window === window, button.isEnabled, !button.isHiddenOrHasHiddenAncestor,
                    button.visibleRect.contains(button.convert(point, from: nil))
                {
                    button.performClick(nil)
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw UserIssue("No visible, enabled Skip setup button between Back and Continue.")
    }

    /// Send one local click and wait for its actual transition. Re-sending
    /// on a timer could skip a page when AppKit processes a slow event.
    private func changeSetupStep(to step: Int) async throws {
        let from = studio.setupStep
        guard abs(from - step) == 1 else { throw UserIssue("Unexpected onboarding page \(from).") }
        let window = windows.onboarding
        try press(step > from ? "setup.continue" : "setup.back", in: window)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while studio.setupStep == from && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard studio.setupStep == step else {
            throw UserIssue("Setup did not reach step \(step) (\(studio.setupStep)).")
        }
        try await settle()
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.displayIfNeeded()
    }

    private func checkEndLive() async throws {
        // Closing the activity popover and dispatching the matched event
        // pair can span more than one display update. Never press twice.
        try press("live.end", in: windows.command)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while studio.liveActive && .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard !studio.liveActive else { throw UserIssue("End Live did not stop the session.") }
        guard studio.mode == .dryRun else { throw UserIssue("Live did not restore Dry run.") }
        guard studio.snapshot.tasks.isEmpty else {
            throw UserIssue("The local file checks unexpectedly created an agent.")
        }
        try await settle()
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
        try await settle()
        guard statusItem?.button?.toolTip == Brand.name + " · Live preview running" else {
            throw UserIssue("The menu bar did not indicate observation.")
        }
        try useStatusMenu("Pause All")
        for _ in 0..<100 {
            if studio.commandAgent?.state == .paused { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard studio.commandAgent?.state == .paused, studio.commandAgent?.preview == nil else {
            throw UserIssue("Pause All failed to release the preview.")
        }
        studio.control(.resume, task.id)
        for _ in 0..<120 {
            if studio.commandAgent?.state == .waitingForEvent && studio.commandAgent?.preview != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try useStatusMenu("Stop Live Previews")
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
        try await settle()
        guard statusItem?.button?.toolTip == Brand.name else {
            throw UserIssue("Live preview indicator did not clear.")
        }
        print("Menu bar controls and live preview passed without inference.")
    }

    private func checkLocalPlanner(_ output: URL) async throws {
        guard studio.isTesting, studio.target == "demo", studio.preferences.localOnly,
            !studio.preferences.shareImage, studio.followup == nil
        else { throw UserIssue("The on-device check needs a fresh text-only demo.") }
        let previous = studio.activeCommand
        studio.preferences.provider = .apple
        defer { studio.preferences.provider = .mock }
        studio.mode = .autonomous
        studio.draft = "Look up Aurora in the catalogue using the search box and search button."
        studio.verifyText = "Results for Aurora"
        studio.finishOnMatch = true
        studio.submit()
        try await waitForTask(mode: .autonomous, after: previous, seconds: 60)
        guard let result = studio.commandAgent, result.provider == "apple", result.target == "demo",
            result.metrics["local_completions"]?.double == 1,
            result.metrics["llm_calls"]?.double == 2,
            result.history == ["type · VERIFIED", "click · VERIFIED"],
            RenderedPreview(result)?.elements.contains(where: { $0.text == "Results for Aurora" })
                == true
        else { throw UserIssue("The on-device search could not be verified.") }
        studio.page = .agents
        try await render(windows.workspace, "apple-search", output)
        print("On-device Apple planner, two verified actions and local completion passed.")
    }

    private func waitForTask(mode: Mode, after previous: String? = nil, seconds: Int = 15) async throws {
        for _ in 0..<(seconds * 10) {
            if let issue = studio.problem { throw UserIssue(issue) }
            if let task = studio.commandAgent, task.id != previous, task.mode == mode,
                task.state == .paused
            {
                throw UserIssue("Task paused: " + task.summary)
            }
            if let task = studio.commandAgent, task.id != previous, task.mode == mode,
                task.state.isTerminal
            {
                guard task.state == .completed, task.preview != nil else {
                    throw UserIssue("Task failed: " + task.summary)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let current = studio.commandAgent?.state.rawValue ?? "none"
        throw UserIssue(
            "No terminal task in \(seconds) s (\(mode.rawValue), current \(current), connection \(studio.connection.rawValue), \(studio.status ?? "no status"))"
        )
    }

    private func inspectLiveActivity(_ name: String, in output: URL) async throws {
        // AppKit can retain the closed popover window for reuse. Count
        // visible transitions only, and never submit the button twice.
        let previous = Set(
            (windows.command.childWindows ?? []).filter(\.isVisible).map(ObjectIdentifier.init))
        func presented() -> [NSWindow] {
            (windows.command.childWindows ?? []).filter {
                $0.isVisible && !previous.contains(ObjectIdentifier($0))
            }
        }
        try press("live.activity", in: windows.command)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while presented().isEmpty && .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try await settle()
        let shown = presented()
        guard shown.count == 1, let panel = shown.first, studio.liveActive,
            panel.frame.width <= 420, panel.frame.height < 500
        else { throw UserIssue("Expected one bounded activity panel in \(name), found \(shown.count).") }
        let count = name.hasSuffix("empty") ? 0 : 3
        if count == 0 {
            guard panel.frame.height < 250 else { throw UserIssue("Unexpected empty panel size.") }
        } else {
            try checkVisibleRows((0..<count).map { "live.activity.row.\($0)" }, in: panel)
        }
        try await render(panel, name, output)
        try press("live.activity.done", in: panel)
        let closing = ContinuousClock.now.advanced(by: .seconds(3))
        while panel.isVisible && .now < closing {
            try await Task.sleep(for: .milliseconds(25))
        }
        try await settle()
        guard !panel.isVisible, studio.liveActive, !studio.microphoneActive else {
            throw UserIssue("Closing Activity did not return to the original Live session.")
        }
    }

    private func inspectAttribution(_ source: DecisionSource, name: String, output: URL) async throws {
        guard
            let task = studio.snapshot.tasks.first(where: { $0.decisions?.first?.proposedBy == source }),
            task.state == .completed, task.provider == "mock", task.target == "demo",
            let decisions = task.decisions, decisions.map(\.verb) == [.type, .click, .read],
            decisions.allSatisfy({ $0.proposedBy == source && $0.outcome == .verified && !$0.reviewed })
        else { throw UserIssue("Unexpected action attribution in the verified local demo.") }
        let previous = studio.selected
        let priorTheme = studio.preferences.appearance
        defer {
            studio.selected = previous
            studio.preferences.appearance = priorTheme
        }
        studio.selected = task.id
        try await settle()
        try checkVisibleRows(["inspector.breakdown"], in: windows.workspace)
        try press("inspector.sources", in: windows.workspace)
        let rows = decisions.indices.map { "inspector.\(source.rawValue).\($0)" }
        // Do not change appearance halfway through a disclosure animation.
        // Wait for measured rows in this task instead of a fixed render delay.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while .now < deadline {
            if (try? checkVisibleRows(rows, in: windows.workspace)) != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try checkVisibleRows(rows, in: windows.workspace)
        for theme in [Preferences.Appearance.light, .dark] {
            studio.preferences.appearance = theme
            try await render(windows.workspace, "\(name)-\(theme.rawValue.lowercased())", output)
            try checkVisibleRows(rows, in: windows.workspace)
        }
        try press("inspector.sources", in: windows.workspace)
        try await settle()
    }

    private func checkVisibleRows(_ rows: [String], in window: NSWindow) throws {
        var bottom = CGFloat.zero
        for name in rows {
            guard let box = studio.setupBounds[name] else {
                throw UserIssue("The activity row was not presented (\(name)).")
            }
            guard box.minY >= bottom,
                box.height >= 20, box.width >= 260, box.minX >= 0,
                box.maxX <= window.frame.width, box.maxY <= window.frame.height
            else { throw UserIssue("Activity row overlapping or clipped (\(name), \(box)).") }
            bottom = box.maxY
        }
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
        if name.hasPrefix("live-activity") {
            guard let surface = bitmap.colorAt(x: 10, y: 10)?.usingColorSpace(.sRGB),
                surface.alphaComponent > 0.98,
                (surface.brightnessComponent < 0.5) == (studio.preferences.appearance == .dark)
            else { throw UserIssue("The Live activity surface is transparent or has the wrong theme.") }
        }
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw UserIssue("Could not encode \(name)")
        }
        try png.write(to: output.appendingPathComponent(name + ".png"), options: .atomic)
        print("\(name) \(Int(view.bounds.width)) × \(Int(view.bounds.height)) pt")
    }
}
