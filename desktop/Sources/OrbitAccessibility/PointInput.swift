import AppKit
import ApplicationServices
import Carbon
import OrbitCore

enum PointInput {
    static func requireFocus(_ tree: NativeTree) throws {
        guard AXIsProcessTrusted(), tree.process.isActive,
            let active = tree.app.element(kAXFocusedWindowAttribute), CFEqual(active, tree.window)
        else { throw UserIssue("Return to the assigned window before using companion input.") }
    }

    @discardableResult
    static func verify(_ point: CGPoint, in tree: NativeTree) throws -> AXUIElement {
        try requireFocus(tree)
        guard point.x.isFinite, point.y.isFinite, tree.frame.contains(point) else {
            throw UserIssue("The point is outside the assigned window.")
        }
        var hit: AXUIElement?
        let root = AXUIElementCreateSystemWide()
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success,
            let hit, hit.pid == tree.process.processIdentifier, !hit.protected, tree.permitsWrite(hit),
            let owning = hit.element(kAXWindowAttribute), CFEqual(owning, tree.window)
        else { throw UserIssue("Another window covers this point or the control is protected.") }
        return hit
    }

    static func click(at point: CGPoint, twice: Bool, tree: NativeTree, gate: NativeGate, epoch: Int)
        throws
    {
        guard gate.allowVisual else { throw UserIssue("Point interaction is disabled.") }
        defer { gate.releaseHeld() }
        for count in 1...(twice ? 2 : 1) {
            try verify(point, in: tree)
            guard
                let down = CGEvent(
                    mouseEventSource: nil, mouseType: .leftMouseDown,
                    mouseCursorPosition: point, mouseButton: .left),
                let up = CGEvent(
                    mouseEventSource: nil, mouseType: .leftMouseUp,
                    mouseCursorPosition: point, mouseButton: .left)
            else { throw UserIssue("macOS could not create mouse events.") }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(count))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(count))
            try gate.post(down, epoch: epoch, heldAt: point)
            try gate.post(up, epoch: epoch)
        }
    }

    static func drag(
        from start: CGPoint, to destination: String, in tree: NativeTree,
        gate: NativeGate, epoch: Int
    ) throws {
        let coordinates = destination.components(separatedBy: ",")
        guard gate.allowVisual, coordinates.count == 2,
            let x = Double(coordinates[0].trimmingCharacters(in: .whitespaces)),
            let y = Double(coordinates[1].trimmingCharacters(in: .whitespaces))
        else { throw UserIssue("Use a visible endpoint inside the assigned window.") }
        let end = CGPoint(x: tree.frame.minX + x, y: tree.frame.minY + y)
        try verify(start, in: tree)
        try verify(end, in: tree)
        guard
            let down = CGEvent(
                mouseEventSource: nil, mouseType: .leftMouseDown,
                mouseCursorPosition: start, mouseButton: .left)
        else {
            throw UserIssue("macOS could not start a drag.")
        }
        defer { gate.releaseHeld() }
        try gate.post(down, epoch: epoch, heldAt: start)
        for index in 1...12 {
            let t = CGFloat(index) / 12
            let next = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            try verify(next, in: tree)
            guard
                let drag = CGEvent(
                    mouseEventSource: nil, mouseType: .leftMouseDragged,
                    mouseCursorPosition: next, mouseButton: .left)
            else { throw UserIssue("macOS interrupted the drag.") }
            try gate.post(drag, epoch: epoch, heldAt: next)
        }
    }

    static func scroll(_ direction: String, in tree: NativeTree, gate: NativeGate, epoch: Int) throws {
        guard gate.allowVisual, let pointer = CGEvent(source: nil)?.location,
            let scroll = CGEvent(
                scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                wheel1: direction == "down" ? -5 : 5, wheel2: 0, wheel3: 0)
        else { throw UserIssue("The window does not support a scoped scroll action.") }
        try verify(pointer, in: tree)
        scroll.location = pointer
        try gate.post(scroll, epoch: epoch)
    }

    static func shortcut(_ key: String) -> (Int, CGEventFlags)? {
        switch key.lowercased() {
        case "return", "enter": (kVK_Return, [])
        case "tab": (kVK_Tab, [])
        case "escape": (kVK_Escape, [])
        case "space": (kVK_Space, [])
        case "arrowleft", "left": (kVK_LeftArrow, [])
        case "arrowright", "right": (kVK_RightArrow, [])
        case "arrowup", "up": (kVK_UpArrow, [])
        case "arrowdown", "down": (kVK_DownArrow, [])
        case "cmd+a": (kVK_ANSI_A, .maskCommand)
        case "cmd+f": (kVK_ANSI_F, .maskCommand)
        case "cmd+=", "cmd++": (kVK_ANSI_Equal, .maskCommand)
        case "cmd+-": (kVK_ANSI_Minus, .maskCommand)
        case "cmd+shift+]": (kVK_ANSI_RightBracket, [.maskCommand, .maskShift])
        case "cmd+shift+[": (kVK_ANSI_LeftBracket, [.maskCommand, .maskShift])
        default: nil
        }
    }

    static func press(_ key: String, in tree: NativeTree, gate: NativeGate, epoch: Int) throws {
        try requireFocus(tree)
        guard gate.mode == .companion, let focus = tree.selected, !focus.protected,
            focus.pid == tree.process.processIdentifier,
            let owner = focus.element(kAXWindowAttribute), CFEqual(owner, tree.window),
            let current = tree.app.element(kAXFocusedUIElementAttribute), CFEqual(focus, current),
            let (code, flags) = shortcut(key),
            let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true),
            let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false)
        else { throw UserIssue("This key or focused control is unavailable.") }
        down.flags = flags
        up.flags = []
        try requireFocus(tree)
        guard tree.permitsWrite(focus),
            let target = tree.app.element(kAXFocusedUIElementAttribute), CFEqual(focus, target)
        else { throw UserIssue("The focused control changed or became disabled.") }
        try gate.post(down, epoch: epoch)
        // The matching key-up is unconditional, even if an emergency stop just arrived.
        up.setIntegerValueField(.eventSourceUserData, value: NativeGate.eventTag)
        up.post(tap: .cghidEventTap)
    }
}
