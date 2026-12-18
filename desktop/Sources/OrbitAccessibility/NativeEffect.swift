import AppKit
import ApplicationServices
import OrbitCore

/// Local observations for the lifetime of a single dispatch. A different
/// tree fingerprint invalidates an old plan but does not prove an effect.
enum NativeEffect {
    /// Re-read only. The first four checks cover normal control changes.
    /// A linked output can arrive later when an app loads results.
    struct Polling {
        let delays: [Duration]
        private let deadline: ContinuousClock.Instant

        init(_ verb: Action.Verb, linked: Bool, start: ContinuousClock.Instant = .now) {
            var waits = [85, 85, 85, 85]
            if verb == .click && linked { waits += [150, 230, 350, 450] }
            delays = waits.map { .milliseconds($0) }
            // A single tree read can itself be slow. Do not begin another
            // full traversal after this budget or outlive the RPC window.
            deadline = start.advanced(by: .milliseconds(2250))
        }

        func canRead(at now: ContinuousClock.Instant = .now) -> Bool { now < deadline }
    }

    struct Control {
        let element: Element
        var selected: Bool?
        var expanded: Bool?
        var enabled: Bool?
        var selection: CFRange?

        /// A reusable handle does not identify the operation behind a button.
        /// Require the reviewed role, bounds, label and state up to dispatch.
        func matchesPress(_ current: Self, liveText: String) -> Bool {
            !element.sensitive && element.bounds?.valid == true && element == current.element
                && element.text == liveText && expanded == current.expanded
                && selected == current.selected && enabled == current.enabled && enabled != false
        }

        func changed(to new: Self) -> Bool {
            guard !element.sensitive, !new.element.sensitive,
                NativeEffect.sameIdentity(element, new.element),
                element.role == new.element.role, element.role != kAXWindowRole,
                element.role != kAXApplicationRole
            else { return false }
            if element.text != new.element.text { return true }
            // Missing accessibility attributes are not a state transition.
            if let selected, let current = new.selected, selected != current { return true }
            if let expanded, let current = new.expanded, expanded != current { return true }
            if let enabled, let current = new.enabled, enabled != current { return true }
            if let selection, let current = new.selection,
                selection.location != current.location || selection.length != current.length
            {
                return true
            }
            return false
        }

        /// Only a unique accessibility identifier can connect two *handles*.
        /// Anonymous outputs need the same live object, path and bounds.
        func linkedChange(
            to next: Self, source: Element, currentSource: Element, stillLinked: Bool,
            sameAnonymousHandle: Bool = false
        ) -> Bool {
            guard stillLinked, source.id == currentSource.id, source.role == currentSource.role,
                !source.sensitive, !currentSource.sensitive, source.id != element.id,
                element.id == next.element.id,
                element.id.hasPrefix("ax_")
                    || (sameAnonymousHandle && element.id.hasPrefix("volatile_")
                        && element.bounds == next.element.bounds),
                element.bounds?.valid == true, next.element.bounds?.valid == true
            else { return false }
            return changed(to: next)
        }
    }

    /// Direct witnesses already require the exact AX handle. A volatile
    /// reference includes the label, which can change during the action.
    private static func sameIdentity(_ old: Element, _ new: Element) -> Bool {
        old.id == new.id || (old.id.hasPrefix("volatile_") && new.id.hasPrefix("volatile_"))
    }

    static func progressed(from before: Double, to after: Double, direction: String) -> Bool {
        guard before.isFinite, after.isFinite else { return false }
        switch direction {
        case "down": return after > before
        case "up": return after < before
        default: return false
        }
    }

    /// An untargeted wheel has no AX scrollbar receipt. Require multiple
    /// visible controls to move together in the expected direction. Position
    /// changes are relative to the pinned window, never to the screen.
    static func scrolled(_ old: [Element], to new: [Element], direction: String) -> Bool {
        var prior = [String: Element]()
        for item in old where !item.sensitive {
            guard prior.updateValue(item, forKey: item.id) == nil else { return false }
        }
        var displacements = [Double]()
        for item in new where !item.sensitive {
            guard let first = prior.removeValue(forKey: item.id),
                first.role == item.role, item.text == first.text, !item.text.isEmpty,
                first.role != kAXWindowRole, first.role != kAXScrollBarRole,
                let from = first.bounds, let to = item.bounds, from.valid, to.valid,
                abs(from.x - to.x) <= 1, abs(from.width - to.width) <= 1,
                abs(from.height - to.height) <= 1, abs(from.y - to.y) >= 3,
                progressed(from: to.y, to: from.y, direction: direction)
            else { continue }
            let delta = from.y - to.y
            if displacements.contains(where: { abs($0 - delta) <= 1 }) { return true }
            displacements.append(delta)
        }
        return false
    }

    static func landed(_ old: Element, at new: Element, destination: String?) -> Bool {
        guard let destination, sameIdentity(old, new), old.role == new.role,
            !old.sensitive, !new.sensitive,
            let before = old.bounds?.cg, let after = new.bounds?.cg
        else { return false }
        let values = destination.split(separator: ",", omittingEmptySubsequences: false)
        guard values.count == 2, let x = Double(values[0]), let y = Double(values[1]),
            x.isFinite, y.isFinite
        else { return false }
        let point = CGPoint(x: x, y: y)
        return !before.contains(point) && after.contains(point)
            && hypot(after.midX - before.midX, after.midY - before.midY) > 2
    }
}

/// A witness can be the exact pressed control or a visible control explicitly
/// linked to it by the app. Never read a linked object in another window.
struct NativeWitness {
    private let handle: AXUIElement
    private let baseline: NativeEffect.Control
    private let source: (handle: AXUIElement, element: Element)?
    var linked: Bool { source != nil }

    private static func state(
        _ handle: AXUIElement, in tree: NativeTree, trackSelection: Bool = false
    ) -> NativeEffect.Control? {
        var matches = tree.handles.lazy.filter { CFEqual(handle, $0.value) }.makeIterator()
        guard let id = matches.next()?.key, matches.next() == nil,
            let item = tree.elements.first(where: { $0.id == id }), !item.sensitive,
            item.bounds?.valid == true, handle.pid == tree.process.processIdentifier,
            !handle.protected, !handle.bool("AXHidden")
        else { return nil }
        var range: CFRange?
        if trackSelection, let raw = handle.attribute(kAXSelectedTextRangeAttribute),
            CFGetTypeID(raw) == AXValueGetTypeID()
        {
            let boxed = raw as! AXValue
            var value = CFRange()
            if AXValueGetType(boxed) == .cfRange, AXValueGetValue(boxed, .cfRange, &value),
                value.location >= 0, value.length >= 0
            {
                range = value
            }
        }
        return .init(
            element: item,
            selected: handle.attribute(kAXSelectedAttribute) as? Bool,
            expanded: handle.attribute(kAXExpandedAttribute) as? Bool,
            enabled: handle.attribute(kAXEnabledAttribute) as? Bool, selection: range)
    }

    static func capture(
        action: Action, control: AXUIElement?, tree: NativeTree, explicitMasks: Bool
    ) -> [Self] {
        guard [.click, .doubleClick, .drag, .press].contains(action.action),
            let primary = control ?? (action.action == .press ? tree.selected : nil),
            let first = state(primary, in: tree, trackSelection: action.action == .press)
        else { return [] }
        var witnesses = [Self(handle: primary, baseline: first, source: nil)]
        if !explicitMasks && !tree.clipped && action.action != .drag {
            for link in primary.relatedControls(limit: 8)
            where !CFEqual(primary, link) {
                if let current = state(link, in: tree),
                    current.element.id.hasPrefix("ax_") || link.hasNoIdentifier,
                    tree.matchesControl(current.element.id, control: link, requireEnabled: false)
                {
                    witnesses.append(
                        .init(handle: link, baseline: current, source: (primary, first.element)))
                }
            }
        }
        return witnesses
    }

    func matchesPress(id: String, control: AXUIElement, in tree: NativeTree) -> Bool {
        guard !linked, baseline.element.id == id, CFEqual(control, handle),
            tree.matchesControl(id, control: handle),
            let current = Self.state(handle, in: tree), !handle.protected
        else { return false }
        let text = handle.observedText(role: baseline.element.role, sensitive: false)
        return baseline.matchesPress(current, liveText: text.content)
    }

    func verifies(_ action: Action, in tree: NativeTree) -> Bool {
        if let source {
            // Only credit a replacement output if the original sender still
            // links to it in the pinned window. Never retarget the press.
            let id = baseline.element.id
            guard !tree.clipped, action.action != .drag,
                let output = tree.handles[id], !CFEqual(output, source.handle),
                CFEqual(handle, output)
                    || !tree.handles.values.contains(where: { CFEqual(handle, $0) }),
                let sender = tree.elements.first(where: { $0.id == source.element.id }),
                tree.matchesControl(sender.id, control: source.handle, requireEnabled: false),
                tree.matchesControl(id, control: output, requireEnabled: false),
                let next = Self.state(output, in: tree)
            else { return false }
            let member = source.handle.relatedControls(limit: 8).contains { CFEqual($0, output) }
            return baseline.linkedChange(
                to: next, source: source.element, currentSource: sender, stillLinked: member,
                sameAnonymousHandle: id.hasPrefix("volatile_") && CFEqual(handle, output)
                    && output.hasNoIdentifier)
        }
        guard let next = Self.state(handle, in: tree, trackSelection: action.action == .press)
        else { return false }
        if action.action == .drag {
            return NativeEffect.landed(baseline.element, at: next.element, destination: action.value)
        }
        return baseline.changed(to: next)
    }
}

struct NativeScrollReceipt {
    let handle: AXUIElement
    let previous: Double

    func verifies(_ direction: String, in tree: NativeTree) -> Bool {
        guard handle.pid == tree.process.processIdentifier, handle.role == kAXScrollBarRole,
            let owner = handle.element(kAXWindowAttribute), CFEqual(owner, tree.window),
            !handle.protected, !handle.bool("AXHidden"),
            let area = handle.frame, area.intersects(tree.frame),
            let current = handle.number(kAXValueAttribute)
        else { return false }
        return NativeEffect.progressed(from: previous, to: current, direction: direction)
    }
}
