import ApplicationServices
import CryptoKit
import Foundation
import OrbitCore

/// Local evidence for replacing the entire value of a single AX text control.
/// Only the combined window fingerprint crosses IPC. Never retain a second
/// copy of the field text or use its label as a substitute for an AX value.
struct NativeEdit: Equatable {
    static let valueLimit = 1200
    private let digest: SHA256.Digest
    let complete: Bool

    init?(role: String, sensitive: Bool, value: String?, clipped: Bool) {
        guard !sensitive, [kAXTextFieldRole, kAXTextAreaRole].contains(role),
            let value, value.utf8.count <= 16384
        else { return nil }
        digest = SHA256.hash(data: Data(value.utf8))
        complete = !clipped && value.dropFirst(Self.valueLimit).isEmpty
    }

    var revision: String {
        Data(digest).base64EncodedString() + (complete ? "+" : "-")
    }

    func canReplace(with text: String) -> Bool {
        complete && text.utf8.count <= 16384 && digest != SHA256.hash(data: Data(text.utf8))
    }

    func verifies(_ text: String, after: Self?) -> Bool {
        canReplace(with: text) && after?.digest == SHA256.hash(data: Data(text.utf8))
    }

    func stillMatches(snapshot: Self?, live: Self?) -> Bool {
        snapshot == self && live == self
    }
}

/// Native AX selection operates on a row or cell itself. It does not take
/// a second option name like a browser select element.
enum NativeControlRules {
    /// Some controls never publish AXEnabled. If an explicit enabled state
    /// was reviewed, losing that evidence also invalidates the action.
    static func permitsWrite(observed: Bool?, live: Bool?) -> Bool {
        live != false && (observed == nil || (observed == true && live == true))
    }

    static func matchesSelection(
        id: String, value: String?, elements: [Element], viewport: CGSize, clipped: Bool
    ) -> Bool {
        guard !clipped, let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            value.unicodeScalars.count <= 160,
            value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        else { return false }
        let matches = elements.filter {
            ($0.role == kAXRowRole || $0.role == kAXCellRole) && $0.text == value
        }
        guard matches.count == 1, let row = matches.first, row.id == id, !row.sensitive,
            elements.lazy.filter({ $0.id == id }).count == 1, let rect = row.bounds, rect.valid
        else { return false }
        return CGRect(origin: .zero, size: viewport).contains(rect.cg)
    }

    /// A missing scrollbar on a named control never authorizes a different
    /// control or a system wheel event. Resolve window-wide candidates lazily.
    static func scrollbar<T>(
        targeted: Bool, linked: T?, inWindow: @autoclosure () -> [T], allowPointer: Bool
    ) throws -> T? {
        if targeted {
            guard let linked else {
                throw UserIssue("The chosen control has no vertical scrollbar.")
            }
            return linked
        }
        let candidates = inWindow()
        guard candidates.count <= 1 else {
            throw UserIssue("Choose one scrollable control in the assigned window.")
        }
        if let only = candidates.first { return only }
        guard allowPointer else {
            throw UserIssue("The assigned window has no available vertical scrollbar.")
        }
        return nil
    }
}

extension NativeTree {
    func permitsWrite(_ control: AXUIElement) -> Bool {
        let live = control.attribute(kAXEnabledAttribute) as? Bool
        guard live != false, !control.bool("AXHidden") else { return false }
        for row in elements where row.enabled != nil {
            guard let handle = handles[row.id], CFEqual(handle, control) else { continue }
            if !NativeControlRules.permitsWrite(observed: row.enabled, live: live) { return false }
        }
        return true
    }

    func matchesControl(_ id: String, control: AXUIElement, requireEnabled: Bool = true) -> Bool {
        guard let current = handles[id], CFEqual(current, control),
            let row = elements.first(where: { $0.id == id }), current.role == row.role,
            !row.sensitive,
            let owner = current.element(kAXWindowAttribute), CFEqual(owner, window),
            current.pid == process.processIdentifier, !current.protected, !current.bool("AXHidden"),
            !requireEnabled
                || NativeControlRules.permitsWrite(
                    observed: row.enabled, live: current.attribute(kAXEnabledAttribute) as? Bool),
            let bounds = current.frame, bounds.intersects(frame),
            bounds.intersection(frame).offsetBy(dx: -frame.minX, dy: -frame.minY) == row.bounds?.cg
        else { return false }
        return true
    }

    func matchesEdit(id: String, control: AXUIElement, revision: NativeEdit, writing: Bool) -> Bool {
        guard matchesControl(id, control: control, requireEnabled: writing),
            let field = elements.first(where: { $0.id == id })
        else { return false }
        let current = control.observedText(role: field.role, sensitive: control.protected)
        return current.content == field.text
            && revision.stillMatches(snapshot: edits[id], live: current.edit)
    }

    func matchesSelection(_ action: Action, control: AXUIElement) -> Bool {
        guard action.target?.type == .element, let id = action.target?.id,
            NativeControlRules.matchesSelection(
                id: id, value: action.value, elements: elements, viewport: frame.size, clipped: clipped),
            matchesControl(id, control: control), !control.protected
        else { return false }
        return control.observedText(role: control.role, sensitive: false).content
            == action.value
    }
}
