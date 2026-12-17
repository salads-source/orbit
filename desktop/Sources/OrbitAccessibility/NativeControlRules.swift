import ApplicationServices
import Foundation
import OrbitCore

/// Native AX selection operates on a row or cell itself. It does not take
/// a second option name like a browser select element.
enum NativeControlRules {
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
    func matchesSelection(_ action: Action, control: AXUIElement) -> Bool {
        guard action.target?.type == .element, let id = action.target?.id,
            NativeControlRules.matchesSelection(
                id: id, value: action.value, elements: elements, viewport: frame.size, clipped: clipped),
            let current = handles[id], CFEqual(current, control),
            let row = elements.first(where: { $0.id == id }), current.role == row.role,
            let owner = current.element(kAXWindowAttribute), CFEqual(owner, window),
            current.pid == process.processIdentifier, !current.protected, !current.bool("AXHidden"),
            current.attribute(kAXEnabledAttribute) as? Bool != false,
            let bounds = current.frame, bounds.intersects(frame),
            bounds.intersection(frame).offsetBy(dx: -frame.minX, dy: -frame.minY) == row.bounds?.cg,
            current.observedText(role: row.role, sensitive: false).content == action.value
        else { return false }
        return true
    }
}
