import AppKit
import OrbitCore
import OrbitUI

@MainActor extension OrbitApp {
    func useStatusMenu(_ title: String) throws {
        guard studio.isTesting, let item = statusItem, let menu = item.menu, menu.delegate === self
        else {
            throw UserIssue("Orbit status menu unavailable.")
        }
        menuNeedsUpdate(menu)
        guard let command = menu.item(withTitle: title), command.target === self,
            command.isEnabled, command.action != nil
        else {
            throw UserIssue("Status command is unavailable (\(title)).")
        }
        menu.performActionForItem(at: menu.index(of: command))
    }

    /// Dispatch events inside this one test window. Nothing is posted to Quartz.
    func press(_ identifier: String, in window: NSWindow) throws {
        let scoped =
            (window === windows.onboarding && identifier.hasPrefix("setup."))
            || (window === windows.workspace && studio.page == .agents
                && identifier == "inspector.sources")
            || (window === windows.command
                && ["live.offer", "live.begin", "live.end", "live.activity"].contains(identifier))
            || (identifier == "live.activity.done" && studio.liveActive
                && window.parent === windows.command && window !== windows.command)
        if identifier == "live.end" && !studio.liveActive {
            throw UserIssue("There is no Live session to end.")
        }
        guard studio.isTesting, scoped, window.isVisible,
            window.attachedSheet == nil, let root = window.contentView
        else {
            throw UserIssue("Setup window is unavailable.")
        }
        root.layoutSubtreeIfNeeded()
        root.displayIfNeeded()
        guard let bounds = studio.setupBounds[identifier], !bounds.isEmpty,
            bounds.height < 60, bounds.width < 280
        else {
            throw UserIssue("Setup control measurement unavailable (\(identifier)).")
        }
        let point = NSPoint(x: bounds.midX, y: window.frame.height - bounds.midY)
        guard root.convert(root.bounds, to: nil).contains(point) else {
            throw UserIssue("Setup control is clipped (\(identifier)).")
        }
        // The test process may be inactive. A real NSButton at this exact
        // position can consume a first mouse event merely to activate its
        // window. Use the button's own action without changing keyboard focus.
        if let parent = root.superview,
            let button = root.hitTest(parent.convert(point, from: nil)) as? NSButton
        {
            guard button.window === window, button.isEnabled, !button.isHiddenOrHasHiddenAncestor,
                button.visibleRect.contains(button.convert(point, from: nil))
            else { throw UserIssue("The measured test button is unavailable (\(identifier)).") }
            button.performClick(nil)
            return
        }
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            guard
                let mouse = NSEvent.mouseEvent(
                    with: type, location: point,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                    pressure: type == .leftMouseDown ? 1 : 0)
            else {
                throw UserIssue("Cannot create an in-window pointer event.")
            }
            return mouse
        }
        // SwiftUI's global space includes the title bar. AppKit measures
        // event positions from the lower-left of the window.
        // Place a matched pair at the front of this test instance's queue
        // so a pending window update cannot split the down and up events.
        let down = try event(.leftMouseDown)
        let up = try event(.leftMouseUp)
        NSApp.postEvent(up, atStart: true)
        NSApp.postEvent(down, atStart: true)
    }

    func inspectCommand(_ window: NSWindow) throws {
        guard let root = window.contentView else { throw UserIssue("Command bar unavailable") }
        let label = Brand.name + " command bar"
        guard window.accessibilityTitle() == label || root.accessibilityLabel() == label,
            window.firstResponder is NSTextView
        else {
            throw UserIssue("The floating command bar has no accessible title or text focus.")
        }
        print("Command window accessibility title and instruction keyboard focus verified.")
    }

}
