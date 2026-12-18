import AppKit
import ApplicationServices
import CryptoKit
import Foundation
import OrbitCapture
import OrbitCore

public actor NativeSession {
    public nonisolated let gate: NativeGate
    public nonisolated let target: NativeTarget
    private let capture = WindowCapture()
    private let mark: @MainActor @Sendable (CGRect, String) -> Void
    private var window: AXUIElement?
    private var pid: pid_t?
    private var generation = 0
    private var imageDigest: SHA256.Digest?
    private var absenceObserved = false
    private var documentScope: String?
    private var initialWindow: WindowChoice?
    // The engine obtains a separate observation before journalling a verified
    // write. Bind that observation to the edited field, even if other controls
    // have refreshed. Keep the handle and revision local to this actor.
    private var pendingEdit: (id: String, field: AXUIElement, revision: NativeEdit)?
    private var pendingClick: (action: Action, witness: NativeWitness)?

    public init(
        _ target: NativeTarget, gate: NativeGate,
        mark: @escaping @MainActor @Sendable (CGRect, String) -> Void
    ) {
        self.target = target
        self.gate = gate
        self.mark = mark
        window = target.window?.window
        pid = target.window?.owner
        initialWindow = target.window?.boundToDocument == true ? target.window : nil
        absenceObserved = target.requireStopped
    }

    private var wireTarget: String { "native:" + target.bundle }

    private func read(_ epoch: Int) throws -> NativeTree? {
        try gate.check(epoch)
        guard AXIsProcessTrusted() else {
            throw UserIssue("Allow Accessibility to observe a native app.")
        }
        guard let process = try target.process() else {
            guard pid == nil && window == nil else {
                throw UserIssue("The assigned application terminated.")
            }
            absenceObserved = true
            return nil
        }
        guard !absenceObserved else {
            throw UserIssue("The app opened outside this task. Assign it again.")
        }
        if let pid, pid != process.processIdentifier {
            throw UserIssue("The app restarted. Select a new target.")
        }
        let tree = try NativeTree.read(
            process: process, pinned: window, bundle: target.bundle, trackFocus: gate.mode == .companion,
            launchWindow: documentScope == nil ? initialWindow : nil,
            documentScope: documentScope, automatic: initialWindow != nil)
        try gate.check(epoch)
        documentScope = tree.documentScope
        if window == nil { generation += 1 }
        window = tree.window
        pid = process.processIdentifier
        return tree
    }

    public func observe(shareImage: Bool) async throws -> RawView {
        let epoch = try gate.begin()
        imageDigest = nil
        guard let tree = try read(epoch) else {
            return RawView(
                target: wireTarget, generation: generation, fingerprint: "not-running",
                width: 1, height: 1, scale: 1, origin: "",
                elements: [Element(id: "application", role: "AXApplication", text: "Not running")],
                source: "accessibility")
        }
        let image: ImageObservation?
        // An incomplete AX tree may be missing a secure field outside the
        // traversal budget. Do not expose image pixels from an incomplete tree.
        if shareImage && !tree.clipped {
            image = try await capture.capture(tree.identity)
            guard let fresh = try read(epoch), fresh.fingerprint == tree.fingerprint else {
                throw UserIssue("The window changed during capture.")
            }
        } else {
            image = nil
        }
        if let edit = pendingEdit {
            guard
                tree.matchesEdit(
                    id: edit.id, control: edit.field, revision: edit.revision, writing: false)
            else {
                throw UserIssue("The field changed before Orbit could confirm the edit. Check the app.")
            }
            pendingEdit = nil
        }
        if let click = pendingClick {
            guard click.witness.verifies(click.action, in: tree) else {
                throw UserIssue("The click response changed before verification. Check the app.")
            }
            pendingClick = nil
        }
        try gate.check(epoch)
        imageDigest = image.map { SHA256.hash(data: Data($0.encoded.utf8)) }
        return RawView(
            target: wireTarget, generation: generation, fingerprint: tree.fingerprint,
            width: Int(tree.frame.width.rounded()), height: Int(tree.frame.height.rounded()),
            scale: image?.scale ?? 1, origin: "", elements: tree.elements, image: image?.encoded,
            source: "accessibility", recognition: image?.recognition ?? .unavailable)
    }

    public func perform(
        _ action: Action, generation expected: Int, fingerprint: String,
        approvalNonce: String?,
        explicitMasks: Bool
    ) async throws -> Receipt {
        let epoch = try gate.begin(action.action, nonce: approvalNonce)
        guard pendingEdit == nil else { throw UserIssue("The last edit still needs verification.") }
        guard pendingClick == nil else { throw UserIssue("The last click still needs verification.") }
        guard expected == generation else { throw UserIssue("The native window changed.") }
        let tree = try read(epoch)
        if action.action == .openApplication {
            guard gate.mode == .companion || gate.mode == .background, tree == nil,
                fingerprint == "not-running",
                (action.target?.id ?? action.value) == target.bundle
            else {
                throw UserIssue("Only the chosen, stopped application can be opened.")
            }
            return try await launch(epoch)
        }
        guard let tree, tree.fingerprint == fingerprint, generation == expected else {
            throw UserIssue("The visible controls changed. Review a fresh observation.")
        }
        let control: AXUIElement?
        let bounds: CGRect?
        if let id = action.target?.id {
            guard let current = tree.handles[id], !current.protected,
                current.pid == tree.process.processIdentifier,
                !action.action.mutates || tree.permitsWrite(current),
                let rect = current.frame, rect.intersects(tree.frame)
            else {
                throw UserIssue("The control is protected or unavailable.")
            }
            control = current
            bounds = rect.intersection(tree.frame)
        } else if let x = action.target?.x, let y = action.target?.y,
            action.target?.type == .point, let imageDigest, gate.allowVisual
        {
            guard x.isFinite, y.isFinite, x >= 0, y >= 0,
                x < tree.frame.width, y < tree.frame.height,
                let current = try await capture.capture(tree.identity),
                SHA256.hash(data: Data(current.encoded.utf8)) == imageDigest,
                let confirmed = try read(epoch), confirmed.fingerprint == fingerprint
            else {
                throw UserIssue("The visual target changed. Review a fresh observation.")
            }
            control = nil
            bounds = CGRect(x: tree.frame.minX + x - 1, y: tree.frame.minY + y - 1, width: 2, height: 2)
        } else {
            control = nil
            bounds = nil
        }
        if gate.mode != .background && tree.process.isActive, let bounds {
            await mark(
                bounds, action.action.rawValue.replacingOccurrences(of: "_", with: " ").capitalized)
        }
        try gate.check(epoch)
        guard AXIsProcessTrusted(), tree.window.frame == tree.frame else {
            throw UserIssue("The window moved or access was revoked.")
        }
        // A hover or overlay can trigger a new layout while the actor yields.
        if let bounds, action.action.mutates, gate.mode == .companion {
            guard let fresh = try read(epoch), fresh.fingerprint == fingerprint,
                generation == expected, bounds.intersects(fresh.frame)
            else { throw UserIssue("The target changed during the action preview.") }
            if let id = action.target?.id, let control {
                guard let current = fresh.handles[id], CFEqual(current, control)
                else { throw UserIssue("The control changed during the action preview.") }
            }
        }
        var witnessControl = control
        if action.target?.type == .point, let bounds, action.action.mutates {
            witnessControl = try PointInput.verify(
                CGPoint(x: bounds.midX, y: bounds.midY), in: tree)
        }
        let witnesses = NativeWitness.capture(
            action: action, control: witnessControl, tree: tree, explicitMasks: explicitMasks)
        var scrollReceipt: NativeScrollReceipt?
        let validate = {
            if let control, !tree.permitsWrite(control) {
                throw UserIssue("The control is disabled or no longer available.")
            }
            try self.gate.check(epoch)
            guard AXIsProcessTrusted(), !tree.process.isTerminated else {
                throw UserIssue("Application access was interrupted.")
            }
        }
        switch action.action {
        case .highlight:
            return bounds != nil && tree.process.isActive && gate.mode != .background
                ? Receipt(.verified, "Marked the target.")
                : Receipt(.inconclusive, "Target is not visible.")
        case .focusWindow:
            guard gate.mode == .companion else { throw UserIssue("Background focus is not allowed.") }
            try validate()
            _ = tree.process.activate(options: [])
            try tree.window.perform(kAXRaiseAction, validate: validate)
        case .type:
            guard let control, let text = action.value, let id = action.target?.id,
                let before = tree.edits[id], before.complete, !control.protected
            else {
                throw UserIssue("Choose an unprotected text field whose entire value can be checked.")
            }
            guard before.canReplace(with: text) else {
                throw UserIssue("No edit made. Check the existing value and the requested text.")
            }
            try control.set(kAXValueAttribute, text as CFString) {
                // Asking if a control is settable yields to the other app.
                // Reject an intervening edit before sending the AX write.
                guard let fresh = try read(epoch), fresh.fingerprint == fingerprint,
                    fresh.matchesEdit(id: id, control: control, revision: before, writing: true)
                else {
                    throw UserIssue("The text field changed before the edit. Check the target.")
                }
                try validate()
            }
        case .select:
            guard let control, tree.matchesSelection(action, control: control) else {
                throw UserIssue("Choose one visible row or cell with the exact requested text.")
            }
            try control.set(kAXSelectedAttribute, kCFBooleanTrue) {
                // Marking the target and checking whether it is settable both
                // give the app time to recycle its rows or change the selection.
                guard let fresh = try read(epoch), fresh.fingerprint == fingerprint,
                    fresh.matchesSelection(action, control: control)
                else { throw UserIssue("The requested row or cell changed before selection.") }
                try validate()
            }
        case .click, .doubleClick:
            if action.action == .click, let control {
                // Reading related controls can yield to the target app. It
                // might now use the same button for a different operation.
                guard action.target?.type == .element, let id = action.target?.id,
                    let primary = witnesses.first, let fresh = try read(epoch),
                    fresh.fingerprint == fingerprint,
                    primary.matchesPress(id: id, control: control, in: fresh)
                else { throw UserIssue("The control changed before the click. Check the target.") }
                try control.perform(kAXPressAction, validate: validate)
            } else if let bounds {
                try PointInput.click(
                    at: CGPoint(x: bounds.midX, y: bounds.midY),
                    twice: action.action == .doubleClick, tree: tree, gate: gate, epoch: epoch)
            } else {
                throw UserIssue("There is no usable click target.")
            }
        case .drag:
            guard let bounds, let destination = action.value, !explicitMasks else {
                throw UserIssue("A drag cannot cross protected content.")
            }
            try PointInput.drag(
                from: .init(x: bounds.midX, y: bounds.midY), to: destination, in: tree,
                gate: gate, epoch: epoch)
        case .press:
            guard !explicitMasks, let key = action.value else {
                throw UserIssue("No permitted shortcut.")
            }
            try PointInput.press(key, in: tree, gate: gate, epoch: epoch)
        case .scroll:
            scrollReceipt = try scroll(
                action, control: control, tree: tree, epoch: epoch, explicitMasks: explicitMasks)
        default: throw UserIssue("This native action is unsupported.")
        }
        return try await verify(
            action, tree: tree, control: control, epoch: epoch,
            witnesses: witnesses, scroll: scrollReceipt)
    }

    private func scroll(
        _ action: Action, control: AXUIElement?, tree: NativeTree, epoch: Int, explicitMasks: Bool
    ) throws -> NativeScrollReceipt? {
        guard let direction = action.value, ["up", "down"].contains(direction),
            action.target == nil || (action.target?.type == .element && control != nil)
        else {
            throw UserIssue("Invalid scroll.")
        }
        func vertical(_ item: AXUIElement) -> Bool {
            item.role == kAXScrollBarRole
                && item.text(kAXOrientationAttribute) == kAXVerticalOrientationValue
        }
        func linkedBar() -> AXUIElement? {
            guard let control else { return nil }
            if vertical(control) { return control }
            return control.element(kAXVerticalScrollBarAttribute)
        }
        let selected = try NativeControlRules.scrollbar(
            targeted: action.target != nil, linked: linkedBar(),
            inWindow: tree.handles.values.filter(vertical),
            allowPointer: gate.allowVisual && !explicitMasks && !tree.clipped)
        guard let selected else {
            // Untargeted companion scrolling only. PointInput verifies focus,
            // ownership and accessibility hit testing before posting the wheel.
            try PointInput.scroll(direction, in: tree, gate: gate, epoch: epoch)
            return nil
        }
        func validBar() -> Bool {
            guard selected.pid == tree.process.processIdentifier, vertical(selected),
                !selected.protected, tree.permitsWrite(selected),
                let owner = selected.element(kAXWindowAttribute), CFEqual(owner, tree.window),
                let area = selected.frame, area.intersects(tree.frame)
            else { return false }
            if control != nil {
                guard let control, tree.permitsWrite(control),
                    let current = linkedBar(), CFEqual(current, selected)
                else { return false }
            }
            return true
        }
        if validBar(),
            let value = selected.number(kAXValueAttribute), value.isFinite
        {
            let minimum = selected.number(kAXMinValueAttribute) ?? 0
            let maximum = selected.number(kAXMaxValueAttribute) ?? 1
            let next = value + (maximum - minimum) * (direction == "down" ? 0.18 : -0.18)
            try gate.check(epoch)
            guard minimum.isFinite, maximum.isFinite, minimum < maximum, next.isFinite else {
                throw UserIssue("Scroll range is invalid.")
            }
            try selected.set(kAXValueAttribute, NSNumber(value: min(max(next, minimum), maximum))) {
                guard AXIsProcessTrusted(), tree.window.frame == tree.frame, validBar(),
                    selected.number(kAXValueAttribute) == value
                else { throw UserIssue("The scrollbar changed before the action.") }
                try gate.check(epoch)
            }
            return NativeScrollReceipt(handle: selected, previous: value)
        } else {
            throw UserIssue("The selected scrollbar is unavailable.")
        }
    }

    /// Return the already verified handle to the desktop. Never look up the
    /// newly active application to resolve a follow-up after a launch.
    package func launchedTarget() throws -> NativeTarget {
        let epoch = try gate.begin()
        guard gate.mode == .background, target.requireStopped, let pid, let window, let documentScope,
            try target.process()?.processIdentifier == pid
        else {
            throw UserIssue("The launched window is no longer available.")
        }
        let choice = try WindowChoice(
            id: UUID(), title: "Opened window", owner: pid, window: window
        ).bound()
        let metadata = try WindowMetadata.read(window)
        _ = try metadata.requireScope(documentScope, automatic: true)
        guard
            choice.matchesLaunch(
                owner: pid, document: metadata.document, title: metadata.title,
                identifier: metadata.identifier)
        else { throw UserIssue("The launched window changed during handoff.") }
        try gate.check(epoch)
        return NativeTarget(bundle: target.bundle, application: target.application, window: choice)
    }

    private func launch(_ epoch: Int) async throws -> Receipt {
        try gate.check(epoch)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = gate.mode == .companion
        let running = try await NSWorkspace.shared.openApplication(
            at: target.application, configuration: configuration)
        try gate.check(epoch)
        guard running.bundleIdentifier == target.bundle, !running.isTerminated else {
            return Receipt(.inconclusive, "The assigned app did not report a running instance.")
        }
        let owner = running.processIdentifier
        let app = AXUIElementCreateApplication(owner)
        AXUIElementSetMessagingTimeout(app, 0.35)
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(130))
            try gate.check(epoch)
            guard AXIsProcessTrusted(), !running.isTerminated,
                try target.process()?.processIdentifier == owner
            else { throw UserIssue("The launched app or its access changed.") }
            guard running.isFinishedLaunching else { continue }
            var count: CFIndex = 0
            let status = AXUIElementGetAttributeValueCount(
                app, kAXWindowsAttribute as CFString, &count)
            guard try WindowResolution.hasLaunchWindow(status, count: count) else { continue }
            let selected = try await target.focusedWindow(
                pid: owner, allowSingleInactive: gate.mode == .background)
            try gate.check(epoch)
            let bound = try selected.bound()
            try gate.check(epoch)
            initialWindow = bound
            window = bound.window
            pid = owner
            generation += 1
            absenceObserved = false
            if try read(epoch) != nil {
                return Receipt(.verified, "The assigned app opened a window.")
            }
            break
        }
        return Receipt(.inconclusive, "No assigned window appeared.")
    }

    private func verify(
        _ action: Action, tree: NativeTree, control: AXUIElement?, epoch: Int,
        witnesses: [NativeWitness], scroll: NativeScrollReceipt?
    )
        async throws -> Receipt
    {
        let linked = witnesses.contains(where: \.linked)
        let polling = NativeEffect.Polling(action.action, linked: linked)
        for delay in polling.delays {
            try gate.check(epoch)
            guard polling.canRead() else { break }
            try await Task.sleep(for: delay)
            try gate.check(epoch)
            guard polling.canRead(), let fresh = try read(epoch), CFEqual(tree.window, fresh.window),
                fresh.process.processIdentifier == tree.process.processIdentifier
            else { break }
            let verified: Bool
            switch action.action {
            case .type:
                guard let control, !control.protected, let id = action.target?.id,
                    let text = action.value, let before = tree.edits[id],
                    let field = fresh.handles[id], CFEqual(field, control)
                else { return Receipt(.inconclusive, "The edited field changed.") }
                guard let after = fresh.edits[id], before.verifies(text, after: after) else { continue }
                guard fresh.matchesEdit(id: id, control: field, revision: after, writing: false) else {
                    return Receipt(.inconclusive, "The text changed during verification.")
                }
                pendingEdit = (id, field, after)
                verified = true
            case .select:
                guard let control, fresh.matchesSelection(action, control: control) else {
                    return Receipt(.inconclusive, "The requested row or cell changed.")
                }
                verified = control.bool(kAXSelectedAttribute)
            case .focusWindow: verified = (try? PointInput.requireFocus(fresh)) != nil
            case .scroll:
                guard let direction = action.value else { continue }
                if let scroll {
                    verified = scroll.verifies(direction, in: fresh)
                } else {
                    verified =
                        action.target == nil && !fresh.clipped && tree.frame == fresh.frame
                        && NativeEffect.scrolled(tree.elements, to: fresh.elements, direction: direction)
                }
            case .press where action.value?.lowercased() == "tab":
                guard let old = tree.selected, let next = fresh.selected else { continue }
                verified =
                    !CFEqual(old, next) && (try? PointInput.requireFocus(fresh)) != nil
                    && fresh.handles.values.contains(where: { CFEqual($0, next) })
            case .click:
                // Do not let an unrelated change in the engine's next view
                // stand in for a response that has already disappeared.
                let match = witnesses.first(where: { $0.verifies(action, in: fresh) })
                try gate.check(epoch)
                if let match {
                    pendingClick = (action, match)
                    return Receipt(.verified, "The assigned window responded.")
                }
                verified = false
            case .doubleClick, .drag, .press:
                verified = witnesses.contains(where: { $0.verifies(action, in: fresh) })
            default: verified = false
            }
            try gate.check(epoch)
            if verified { return Receipt(.verified, "The assigned window responded.") }
        }
        try gate.check(epoch)
        if action.action == .click {
            return Receipt(
                .inconclusive,
                linked
                    ? "The linked control did not confirm this click."
                    : "No linked control could confirm this click.")
        }
        return Receipt(.inconclusive, "No change could be verified.")
    }
}
