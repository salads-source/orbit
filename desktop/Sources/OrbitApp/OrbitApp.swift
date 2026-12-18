import AppKit
import OrbitCore
import OrbitUI
import SwiftUI

@main
@MainActor
final class OrbitApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let studio: Studio
    let testDirectory: URL?
    lazy var windows = Windows(studio: studio)
    lazy var shortcuts = Shortcuts(studio: studio)
    private(set) var statusItem: NSStatusItem?
    private var quitting = false
    private var voiceCheck: VoiceCheck?

    override init() {
        let testing =
            CommandLine.arguments.contains("--ui-check")
            || CommandLine.arguments.contains("--fixture-check")
        let temporary =
            testing ? URL(fileURLWithPath: "/private/tmp/orbit-ui-" + UUID().uuidString) : nil
        testDirectory = temporary
        studio = Studio(testDirectory: temporary)
        super.init()
    }

    static func main() {
        // Check the identity macOS actually launched. A Swift test binary
        // has a different grant from the installed app. Never prompt, open
        // windows, or read the contents of any app during this check.
        if CommandLine.arguments.contains("--accessibility-status") {
            print(AXIsProcessTrusted() ? "Accessibility granted" : "Accessibility unavailable")
            return
        }
        let app = NSApplication.shared
        let delegate = OrbitApp()
        app.delegate = delegate
        _ = app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        studio.present = { [weak self] presentation in
            guard let self else { return }
            if case .shortcutsChanged = presentation {
                self.shortcuts.update()
            } else if case .command = presentation, self.voiceCheck?.active == true {
                // The dedicated, private review hosts the actual approval controls.
                return
            } else {
                self.windows.show(presentation)
            }
        }
        windows.applyAppearance()
        createMenus()
        if let testDirectory {
            if CommandLine.arguments.contains("--fixture-check") {
                Task { await checkFixture(testDirectory) }
            } else {
                Task { await checkUI(testDirectory) }
            }
            return
        }
        monitorSession()
        shortcuts.start()
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--review-generated"), i + 2 == args.count,
            studio.preferences.onboarded, let review = VoiceCheck(studio: studio, id: args[i + 1])
        {
            voiceCheck = review
            Task {
                await studio.connect()
                review.show()
            }
            return
        }
        if !studio.preferences.onboarded {
            windows.show(.onboarding)
        } else {
            let bar =
                studio.preferences.liveStartup != nil || studio.preferences.showCommandOnLaunch
                || CommandLine.arguments.contains("--command")
            windows.show(bar ? .command : .workspace)
        }
        let entry = studio.preferences.onboarded && studio.preferences.liveStartup != nil
        Task {
            await studio.connect()
            if entry {
                studio.resumeLiveOnLaunch(barVisible: windows.command.isVisible && !NSApp.isHidden)
            }
        }
    }

    func applicationDidHide(_ notification: Notification) {
        if voiceCheck?.active == true { voiceCheck?.stop() }
        if studio.liveActive { studio.toggleLive() }
        studio.cancelVoice()
    }

    private func monitorSession() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(frontChanged),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        for name in [
            NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willPowerOffNotification,
        ] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(lockCredentials), name: name, object: nil)
        }
        // Best effort on systems that also post a screen-lock notification.
        // This signal is only ever allowed to reduce access.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(lockCredentials),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil, suspensionBehavior: .deliverImmediately)
    }

    @objc private func lockCredentials(_ notification: Notification) {
        if voiceCheck?.active == true { voiceCheck?.stop() }
        studio.lockCredentials()
    }
    @objc private func frontChanged(_ notification: Notification) { studio.foregroundChanged() }

    func applicationDidBecomeActive(_ notification: Notification) {
        if testDirectory == nil { shortcuts.refreshEscapeMonitor() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        windows.show(studio.preferences.onboarded ? .workspace : .onboarding)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        quitting = true
        studio.lockCredentials()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        shortcuts.stop()
        Task {
            await studio.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func item(_ title: String, _ action: Selector, _ key: String = "", _ symbol: String? = nil)
        -> NSMenuItem
    {
        let row = NSMenuItem(title: title, action: action, keyEquivalent: key)
        row.target = self
        if let symbol { row.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return row
    }

    private func createMenus() {
        let main = NSMenu()
        let app = NSMenu(title: Brand.name)
        app.addItem(item("About " + Brand.name, #selector(about)))
        app.addItem(item("Settings…", #selector(showSettings), ","))
        app.addItem(.separator())
        app.addItem(
            withTitle: "Hide " + Brand.name, action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h")
        app.addItem(item("Quit " + Brand.name, #selector(quit), "q"))
        let file = NSMenu(title: "File")
        file.addItem(item("New Agent", #selector(newAgent), "n"))
        file.addItem(item("Show Command Bar", #selector(openBar), "k"))
        file.addItem(.separator())
        file.addItem(
            withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = NSMenu(title: "Edit")
        for (title, action, key) in [
            ("Undo", Selector(("undo:")), "z"),
            ("Cut", #selector(NSText.cut(_:)), "x"),
            ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"),
            ("Select All", #selector(NSText.selectAll(_:)), "a"),
        ] {
            edit.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        let window = NSMenu(title: "Window")
        window.addItem(item("Show Workspace", #selector(openWorkspace), "1"))
        window.addItem(item("Privacy", #selector(openPrivacy), "2"))
        window.addItem(
            withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"
        )
        for menu in [app, file, edit, window] {
            let heading = NSMenuItem()
            heading.submenu = menu
            main.addItem(heading)
        }
        NSApplication.shared.mainMenu = main
        NSApplication.shared.windowsMenu = window
        let icon = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        icon.button?.image = NSImage(
            systemSymbolName: "circle.dotted.circle", accessibilityDescription: Brand.name)
        icon.button?.toolTip = Brand.name
        let menu = NSMenu()
        menu.delegate = self
        icon.menu = menu
        statusItem = icon
        observeActivity()
    }

    private func observeActivity() {
        withObservationTracking {
            let live = studio.active.contains { $0.livePreview == true }
            let reviewing = studio.reviewingAudio
            let listening = studio.microphoneActive && !reviewing
            let title =
                reviewing
                ? Brand.name + " · " + studio.voicePhase
                : listening
                    ? Brand.name + " · Microphone on"
                    : live ? Brand.name + " · Live preview running" : Brand.name
            if statusItem?.button?.toolTip != title {
                statusItem?.button?.image = NSImage(
                    systemSymbolName: reviewing
                        ? "waveform"
                        : listening
                            ? "mic.fill" : live ? "eye.circle.fill" : "circle.dotted.circle",
                    accessibilityDescription: title)
                statusItem?.button?.toolTip = title
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeActivity() }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(item("Open " + Brand.name, #selector(openWorkspace), "", "macwindow"))
        menu.addItem(item("Command Bar", #selector(openBar), "", "rectangle.and.pencil.and.ellipsis"))
        menu.addItem(
            item(
                studio.liveActive ? "End Live" : "Start Live…", #selector(live), "",
                studio.liveActive ? "stop.circle" : "waveform.circle"))
        menu.addItem(
            item(
                studio.listeningContinuously
                    ? "Stop Listening"
                    : studio.reviewingAudio
                        ? "Cancel Dictation"
                        : studio.microphoneActive
                            ? "Finish Dictation"
                            : studio.openAIVoiceEnabled
                                ? "Record for OpenAI" : "Start Voice Interaction",
                #selector(toggleVoice), "",
                studio.microphoneActive || studio.listeningContinuously ? "stop.fill" : "mic"))
        if !studio.listeningContinuously {
            let listen = item("Listen Continuously", #selector(toggleSession), "", "waveform.circle")
            listen.isEnabled =
                studio.canDispatch && !studio.microphoneActive && !studio.openAIVoiceEnabled
            menu.addItem(listen)
        }
        if studio.isSpeaking {
            menu.addItem(item("Interrupt Speech", #selector(silence), "", "speaker.slash"))
        }
        menu.addItem(item("New Agent", #selector(newAgent), "", "plus"))
        menu.addItem(
            item(
                "Active Tasks (\(studio.active.count))", #selector(showAgents), "", "square.stack.3d.up")
        )
        menu.addItem(item("Privacy Controls", #selector(openPrivacy), "", "hand.raised"))
        if studio.active.contains(where: { $0.livePreview == true }) {
            menu.addItem(item("Stop Live Previews", #selector(stopPreviews), "", "eye.slash"))
        }
        menu.addItem(.separator())
        menu.addItem(item("Pause All", #selector(pause), "", "pause"))
        menu.addItem(item("Emergency Stop", #selector(stopAll), "", "stop.circle.fill"))
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(showSettings), ",", "gearshape"))
        menu.addItem(item("Quit " + Brand.name, #selector(quit), "q"))
    }

    @objc private func toggleVoice() { studio.talk() }
    @objc private func live() { studio.toggleLive() }
    @objc private func toggleSession() { studio.toggleVoiceSession() }
    @objc private func silence() { studio.cancelVoice() }
    @objc private func openWorkspace() { windows.show(.workspace) }
    @objc private func about() { studio.settings(.about) }
    @objc private func showSettings() { studio.settings(.general) }
    @objc private func showAgents() { studio.open(.agents) }
    @objc private func newAgent() { studio.newAgent() }
    @objc private func openBar() { windows.show(.command) }
    @objc private func openPrivacy() { studio.open(.privacy) }
    @objc private func stopPreviews() {
        for task in studio.active where task.livePreview == true {
            studio.control(.cancel, task.id)
        }
    }
    @objc private func pause() { studio.pauseAll() }
    @objc private func stopAll() { studio.emergencyStop() }
    @objc private func quit() { NSApplication.shared.terminate(nil) }
}
