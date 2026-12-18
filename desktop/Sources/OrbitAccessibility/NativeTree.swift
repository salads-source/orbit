import AppKit
import ApplicationServices
import CryptoKit
import Foundation
import OrbitCapture
import OrbitCore

extension AXUIElement {
    /// Use the same representation during observation and immediately before
    /// selecting a row. A placeholder does not identify a selectable item.
    func observedText(role: String, sensitive: Bool) -> (
        label: String, content: String, edit: NativeEdit?
    ) {
        var label = text(kAXTitleAttribute)
        if label.isEmpty { label = text(kAXDescriptionAttribute) }
        if label.isEmpty && role != kAXRowRole && role != kAXCellRole {
            label = text(kAXPlaceholderValueAttribute)
        }
        let raw = sensitive ? nil : attribute(kAXValueAttribute)
        let string = raw as? String
        let value =
            string.map { String($0.prefix(NativeEdit.valueLimit)) }
            ?? (raw as? NSNumber).map { String($0.doubleValue) } ?? ""
        let content =
            value.isEmpty || value == label
            ? label : (label.isEmpty ? value : label + ": " + value)
        let edit = NativeEdit(
            role: role, sensitive: sensitive, value: string,
            clipped: !content.dropFirst(1400).isEmpty)
        return (label, String(content.prefix(1400)), edit)
    }
}

enum NativeIdentity {
    /// Letters avoid a hash being misidentified as a payment card or phone number.
    static func identifier(_ seed: String, stable: Bool) -> String {
        let symbols = Array("abcdefghijklmnop".utf8)
        let characters = SHA256.hash(data: Data(seed.utf8)).prefix(16).flatMap { byte in
            [symbols[Int(byte >> 4)], symbols[Int(byte & 15)]]
        }
        return (stable ? "ax_" : "volatile_") + String(decoding: characters, as: UTF8.self)
    }

    static func fingerprint<T: Encodable>(_ input: T) throws -> String {
        SHA256.hash(data: try Wire.encode(input)).map { String(format: "%02x", $0) }.joined()
    }

    /// Local revision only. Missing and explicitly false states invalidate
    /// each other, but neither is proof of a successful interaction.
    static func controlState(enabled: Bool?, selected: Bool?, expanded: Bool?, focused: Bool?)
        -> String
    {
        [enabled, selected, expanded, focused].map { flag in
            flag.map { $0 ? "1" : "0" } ?? "-"
        }.joined()
    }
}

struct NativeTree {
    let window: AXUIElement
    let app: AXUIElement
    let process: NSRunningApplication
    let frame: CGRect
    let title: String
    let elements: [Element]
    let handles: [String: AXUIElement]
    let edits: [String: NativeEdit]
    let documentScope: String
    let fingerprint: String
    let selected: AXUIElement?
    let clipped: Bool

    var identity: WindowIdentity {
        .init(pid: process.processIdentifier, frame: frame, title: title)
    }

    struct Digest: Encodable {
        let owner: pid_t
        let window: Rect
        let title: String
        let elements: [Element]
        let extraState: [String]
    }

    static func read(
        process: NSRunningApplication, pinned: AXUIElement?, bundle: String, trackFocus: Bool,
        launchWindow: WindowChoice?, documentScope: String?, automatic: Bool
    ) throws
        -> NativeTree
    {
        let pid = process.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        let candidates = app.descendants(kAXWindowsAttribute, limit: 64)
        let assigned =
            pinned ?? app.element(kAXFocusedWindowAttribute) ?? app.element(kAXMainWindowAttribute)
        guard let window = assigned, window.pid == pid,
            candidates.contains(where: { CFEqual($0, window) }),
            let frame = window.frame, !window.bool(kAXMinimizedAttribute),
            !window.bool(kAXModalAttribute),
            !candidates.contains(where: { $0.bool(kAXModalAttribute) })
        else {
            throw UserIssue("The assigned window is unavailable or a dialog needs your attention.")
        }
        let metadata = try WindowMetadata.read(window)
        let currentScope = try metadata.requireScope(documentScope, automatic: automatic)
        let title = metadata.title
        let document = metadata.document
        let identifier = metadata.identifier
        if let launchWindow {
            guard CFEqual(window, launchWindow.window),
                launchWindow.matchesLaunch(
                    owner: pid, document: document, title: title, identifier: identifier)
            else { throw UserIssue("That window changed. Name the app and try again.") }
        }
        var handles: [String: AXUIElement] = [:]
        var edits: [String: NativeEdit] = [:]
        var elements: [Element] = []
        // Companion actions are sensitive to foreground focus. Background AX grants
        // remain associated with the pinned window when the user changes applications.
        // A window can retain its title and AX handle while displaying a
        // different document. Only the digest leaves this local snapshot.
        var extra: [String] = [document, identifier]
        if trackFocus {
            let isFocused = app.element(kAXFocusedWindowAttribute).map { CFEqual($0, window) } ?? false
            extra.append("\(process.isActive):\(isFocused)")
        }
        var frontier: [(AXUIElement, String, Int)] = [(window, "0", 0)]
        var index = 0
        var bytes = 0
        var clipped = false
        let limit = 240
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        var identifiers: [String: Int] = [:]
        let selected = app.element(kAXFocusedUIElementAttribute)

        while index < frontier.count {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, AXIsProcessTrusted() else {
                throw UserIssue("Accessibility permission or the response deadline was lost.")
            }
            let (item, path, depth) = frontier[index]
            index += 1
            let role = item.role
            if role == kAXSheetRole || role == "AXDialog" || item.bool(kAXModalAttribute) {
                throw UserIssue("A dialog must be reviewed before continuing.")
            }
            guard item.pid == pid, !role.isEmpty, role.count < 128 else { continue }
            // AXChildren can include hidden subtrees when AXVisibleChildren is unavailable.
            if item.bool("AXHidden") { continue }
            let sensitive = item.protected
            if depth >= 14 || frontier.count >= limit { clipped = true }
            if !sensitive && depth < 14 && frontier.count < limit {
                let remaining = limit - frontier.count
                var children = item.descendants(kAXVisibleChildrenAttribute, limit: remaining)
                if children.isEmpty {
                    children = item.descendants(kAXChildrenAttribute, limit: remaining)
                }
                for (offset, child) in children.enumerated() {
                    frontier.append((child, path + "." + String(offset), depth + 1))
                }
            }
            guard let geometry = item.frame, geometry.intersects(frame) else {
                if sensitive { throw UserIssue("A secure field has no reliable bounds.") }
                continue
            }
            let visible = geometry.intersection(frame).offsetBy(dx: -frame.minX, dy: -frame.minY)
            let identifier = String(item.text(kAXIdentifierAttribute).prefix(256))
            let (label, content, edit) = item.observedText(role: role, sensitive: sensitive)
            let controls: Set<String> = [
                kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXTextFieldRole,
                kAXTextAreaRole, kAXScrollBarRole, kAXSliderRole, kAXMenuItemRole, kAXRowRole,
                kAXCellRole,
            ]
            if content.isEmpty && !sensitive && !controls.contains(role) { continue }
            let stable = !identifier.isEmpty && depth > 0
            let seed = [bundle, role, stable ? identifier : path, stable ? "" : label].joined(
                separator: "\u{1f}")
            var key = NativeIdentity.identifier(seed, stable: stable)
            identifiers[key, default: 0] += 1
            if identifiers[key, default: 0] > 1 {
                // Ambiguous accessibility IDs must invalidate any persistent mask using that ID.
                if let first = elements.firstIndex(where: { $0.id == key }) {
                    let prior = elements[first]
                    let moved = NativeIdentity.identifier(seed + ".first", stable: false)
                    handles[moved] = handles.removeValue(forKey: key)
                    edits[moved] = edits.removeValue(forKey: key)
                    elements[first] = Element(
                        id: moved, role: prior.role, text: prior.text,
                        bounds: prior.bounds, sensitive: prior.sensitive, enabled: prior.enabled,
                        selected: prior.selected, expanded: prior.expanded, focused: prior.focused)
                }
                key = NativeIdentity.identifier(seed + path, stable: false)
            }
            guard handles[key] == nil else { throw UserIssue("Ambiguous accessibility reference.") }
            handles[key] = item
            if let edit {
                edits[key] = edit
                // An empty field and a field containing its own label can
                // look identical in the text exposed to the planner.
                extra.append(edit.revision)
            }
            bytes += content.utf8.count
            guard bytes < 130_000 else { throw UserIssue("This window contains too much text.") }
            let enabled = item.attribute(kAXEnabledAttribute) as? Bool
            let chosen = item.attribute(kAXSelectedAttribute) as? Bool
            let expanded = item.attribute(kAXExpandedAttribute) as? Bool
            let focused = selected.map { CFEqual(item, $0) }
            let interactive =
                controls.contains(role)
                || [
                    "AXComboBox", "AXDisclosureTriangle", "AXLink", "AXMenuButton", "AXMenuBarItem",
                    "AXPopUpButton", "AXScrollArea", "AXSortButton", "AXIncrementor",
                ].contains(role)
            elements.append(
                Element(
                    id: key, role: role, text: sensitive ? "" : content,
                    bounds: Rect(visible), sensitive: sensitive,
                    enabled: interactive ? enabled : nil, selected: interactive ? chosen : nil,
                    expanded: interactive ? expanded : nil, focused: interactive ? focused : nil))
            extra.append(
                NativeIdentity.controlState(
                    enabled: enabled, selected: chosen, expanded: expanded, focused: focused))
        }
        guard window.frame == frame, try WindowMetadata.read(window) == metadata
        else { throw UserIssue("The window changed during observation. Check the target.") }
        let digest = Digest(
            owner: pid, window: Rect(frame), title: title, elements: elements, extraState: extra)
        return .init(
            window: window, app: app, process: process, frame: frame, title: title,
            elements: elements, handles: handles, edits: edits,
            documentScope: currentScope, fingerprint: try NativeIdentity.fingerprint(digest),
            selected: selected, clipped: clipped)
    }
}
