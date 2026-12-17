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

    public init(
        _ target: NativeTarget, gate: NativeGate,
        mark: @escaping @MainActor @Sendable (CGRect, String) -> Void
    ) {
        self.target = target
        self.gate = gate
        self.mark = mark
        window = target.window?.window
        pid = target.window?.owner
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
            process: process, pinned: window, bundle: target.bundle, trackFocus: gate.mode == .companion)
        try gate.check(epoch)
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
        let validate = {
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
            guard let control, let text = action.value, text.utf8.count <= 16384,
                [kAXTextFieldRole, kAXTextAreaRole].contains(control.role), !control.protected
            else {
                throw UserIssue("Choose an editable, unprotected text field.")
            }
            try control.set(kAXValueAttribute, text as CFString, validate: validate)
        case .select:
            guard let control, [kAXRowRole, kAXCellRole].contains(control.role) else {
                throw UserIssue("Select a row or cell.")
            }
            try control.set(kAXSelectedAttribute, kCFBooleanTrue, validate: validate)
        case .click, .doubleClick:
            if action.action == .click, let control {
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
            try scroll(control: control, direction: action.value, tree: tree, epoch: epoch)
        default: throw UserIssue("This native action is unsupported.")
        }
        return try await verify(action, tree: tree, control: control, epoch: epoch)
    }

    private func scroll(control: AXUIElement?, direction: String?, tree: NativeTree, epoch: Int) throws {
        guard let direction, ["up", "down"].contains(direction) else {
            throw UserIssue("Invalid scroll.")
        }
        let scrollbars = tree.handles.values.filter {
            $0.role == kAXScrollBarRole
                && $0.text(kAXOrientationAttribute) == kAXVerticalOrientationValue
        }
        let selected =
            control?.element(kAXVerticalScrollBarAttribute)
            ?? (scrollbars.count == 1 ? scrollbars.first : nil)
        if let selected, selected.pid == tree.process.processIdentifier,
            selected.role == kAXScrollBarRole, !selected.protected,
            let area = selected.frame, area.intersects(tree.frame),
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
                try gate.check(epoch)
                guard AXIsProcessTrusted() else { throw CancellationError() }
            }
        } else {
            try PointInput.scroll(direction, in: tree, gate: gate, epoch: epoch)
        }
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
        absenceObserved = false
        pid = running.processIdentifier
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(130))
            if (try? read(epoch)) != nil {
                return Receipt(.verified, "The assigned app opened a window.")
            }
        }
        return Receipt(.inconclusive, "No assigned window appeared.")
    }

    private func verify(_ action: Action, tree: NativeTree, control: AXUIElement?, epoch: Int)
        async throws -> Receipt
    {
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(85))
            try gate.check(epoch)
            guard let fresh = try read(epoch) else { break }
            let verified: Bool
            switch action.action {
            case .type: verified = control?.text(kAXValueAttribute) == action.value
            case .select: verified = control?.bool(kAXSelectedAttribute) == true
            case .focusWindow: verified = (try? PointInput.requireFocus(fresh)) != nil
            default: verified = fresh.fingerprint != tree.fingerprint
            }
            if verified { return Receipt(.verified, "The assigned window responded.") }
        }
        return Receipt(.inconclusive, "No change could be verified.")
    }
}
