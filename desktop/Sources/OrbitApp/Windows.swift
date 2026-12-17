import AppKit
import Observation
import OrbitCore
import OrbitUI
import SwiftUI

@MainActor final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var dismissal: (() -> Void)?
    override func performClose(_ sender: Any?) { dismissal?(); orderOut(sender) }
}

@MainActor private final class DesktopWindow: NSWindow {
    var closing: (() -> Void)?
    override func close() {
        closing?()
        super.close()
    }
}

@MainActor final class Windows {
    let studio: Studio
    lazy var workspace = window(
        Brand.name, size: .init(width: 1070, height: 680), view: Workspace(studio),
        closing: { [weak self] in self?.studio.closedWorkspace() })
    lazy var onboarding = window(
        "Set up " + Brand.name, size: .init(width: 604, height: 602), view: Onboarding(studio))
    lazy var settings = window(
        "Settings", size: .init(width: 790, height: 590), view: SettingsPanel(studio))
    lazy var command = panel(Brand.name + " command bar", CommandBar(studio))
    lazy var confirmation = panel(Brand.name + " action review", ReviewPanel(studio))
    private var commandShown = false
    private var confirmationShown = false

    init(studio: Studio) {
        self.studio = studio
        observeSize()
    }

    private func window<V: View>(
        _ title: String, size: CGSize, view: V,
        closing: (() -> Void)? = nil
    ) -> NSWindow {
        let window = DesktopWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.closing = closing
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.title = title
        window.titlebarSeparatorStyle = .none
        let hosted = NSHostingView(rootView: view)
        hosted.sizingOptions = [.minSize]
        window.contentView = hosted
        window.setContentSize(size)
        window.center()
        return window
    }

    private func panel<V: View>(_ title: String, _ view: V) -> FloatingPanel {
        let panel = FloatingPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = title
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let hosted = NSHostingView(rootView: view)
        hosted.setAccessibilityLabel(title)
        hosted.sizingOptions = .intrinsicContentSize
        panel.contentView = hosted
        return panel
    }

    private func observeSize() {
        withObservationTracking {
            _ = studio.problem
            _ = studio.status
            _ = studio.snapshot
            _ = studio.emergency
            _ = studio.activeCommand
            _ = studio.commandExpanded
            _ = studio.showVerification
            _ = studio.microphoneActive
            _ = studio.listeningContinuously
            _ = studio.routePreview
            _ = studio.followup
            _ = studio.target
            _ = studio.connection
            _ = studio.reviewId
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observeSize()
                self.resize()
            }
        }
    }

    private func resize() {
        if commandShown && command.isVisible { fit(command, position: false) }
        if confirmationShown && confirmation.isVisible { fit(confirmation, position: false) }
    }

    func fit(_ panel: NSPanel, position: Bool) {
        guard let content = panel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let measured = content.fittingSize
        guard measured.width > 0, measured.height > 0 else { return }
        let screen =
            position
            ? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? NSScreen.main
            : panel.screen ?? NSScreen.main
        var frame = CGRect(
            x: panel.frame.minX, y: panel.frame.maxY - measured.height,
            width: ceil(measured.width), height: ceil(measured.height))
        if let bounds = screen?.visibleFrame {
            if position {
                frame.origin.x = bounds.midX - frame.width / 2
                frame.origin.y = bounds.midY + bounds.height * 0.14 - frame.height / 2
            }
            frame.origin.x = min(max(frame.minX, bounds.minX), bounds.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, bounds.minY), bounds.maxY - frame.height)
        }
        panel.setFrame(frame.integral, display: true)
    }

    func applyAppearance() {
        switch studio.preferences.appearance {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    func show(_ action: Presentation) {
        switch action {
        case .workspace:
            if !studio.keepReviewVisible {
                studio.endCommandEntry()
                command.orderOut(nil)
            }
            if studio.preferences.onboarded { onboarding.orderOut(nil) }
            NSApp.activate()
            workspace.makeKeyAndOrderFront(nil)
        case .settings:
            studio.endCommandEntry()
            NSApp.activate()
            settings.makeKeyAndOrderFront(nil)
        case .onboarding:
            studio.cancelVoice()
            NSApp.activate()
            onboarding.makeKeyAndOrderFront(nil)
        case .command:
            if studio.preferences.onboarded { onboarding.orderOut(nil) }
            studio.beginCommandEntry()
            commandShown = true
            command.dismissal = { [weak self] in self?.studio.endCommandEntry() }
            fit(command, position: !command.isVisible)
            command.makeKeyAndOrderFront(nil)
            Task { @MainActor in self.resize() }
        case .dismissCommand: studio.endCommandEntry(); command.orderOut(nil)
        case .resizeCommand: Task { @MainActor in self.resize() }
        case .confirmation:
            confirmationShown = true
            fit(confirmation, position: !confirmation.isVisible)
            confirmation.orderFrontRegardless()
            Task { @MainActor in self.resize() }
        case .dismissConfirmation:
            if confirmationShown { confirmation.orderOut(nil) }
        case .appearanceChanged: applyAppearance()
        case .shortcutsChanged: break
        }
    }
}
