import AppKit
import CryptoKit
import InteractionSupport
import OrbitAccessibility
import OrbitCore

/// A harness can describe only its own NSControls and tightly bounded
/// expected mutations. Success is graded by the exercise, never the gate.
@MainActor protocol AppKitExercise: AnyObject {
    var choices: Int { get }
    var steps: [Action.Verb] { get }
    var writes: [Action.Verb] { get }
    var fieldValue: String? { get }
    var lastPressed: String? { get }
    var correct: Bool { get }
    func goal(live: Bool) -> String
    func inspect() throws -> AppKitFrame
}

@MainActor struct AppKitFrame {
    typealias Failure = OrbitOpenAICheck.Failure
    let view: RawView
    private let cells: [String: NSCell]

    init(window: NSWindow, prefix: String, controls: [NSControl], expected: [String]) throws {
        guard let content = window.contentView, !window.isVisible, !window.isKeyWindow,
            !window.isMainWindow, let children = content.accessibilityChildren() as? [NSCell],
            children.count == controls.count, !controls.isEmpty, expected.count == controls.count
        else { throw Failure.target }
        var selected: [String: NSCell] = [:]
        let elements = try children.map { cell -> Element in
            guard let control = cell.controlView, control.window === window,
                let index = controls.firstIndex(where: { $0 === control }),
                controls[index].cell === cell, cell.isAccessibilityElement(),
                let role = cell.accessibilityRole()
            else { throw Failure.target }
            let id = cell.accessibilityIdentifier()
            let frame = window.convertFromScreen(cell.accessibilityFrame())
            let value = cell.accessibilityValue() as? String ?? ""
            let text =
                value.isEmpty ? cell.accessibilityTitle() ?? cell.accessibilityLabel() ?? "" : value
            guard id == "\(prefix)-\(index)", selected[id] == nil, text == expected[index],
                content.bounds.contains(frame), !frame.isEmpty
            else { throw Failure.evidence }
            if control is NSButton {
                guard role == .button, cell.isAccessibilityEnabled() else { throw Failure.target }
            } else if let field = control as? NSTextField {
                guard role == (field.isEditable ? .textField : .staticText),
                    !field.isEditable || cell.isAccessibilityEnabled()
                else { throw Failure.target }
            } else {
                throw Failure.target
            }
            selected[id] = cell
            let bounds = Rect(
                x: frame.minX, y: content.bounds.maxY - frame.maxY, width: frame.width,
                height: frame.height)
            return Element(id: id, role: role.rawValue, text: text, bounds: bounds)
        }
        let hash = SHA256.hash(data: try Wire.encode(elements)).map { String(format: "%02x", $0) }
            .joined()
        view = RawView(
            target: FixtureChannel.target, generation: 1, fingerprint: hash,
            width: Int(content.bounds.width), height: Int(content.bounds.height), scale: 1,
            origin: "", elements: elements, source: "application")
        cells = selected
    }

    /// Accept any of the fixture's currently displayed buttons, including
    /// distractors. Text input is limited to the single generated value.
    func reviewed(_ review: Confirmation, verb: Action.Verb, value: String?) throws -> String {
        guard review.verb == verb, review.routineNavigation == nil,
            review.expiresAt > Date().timeIntervalSince1970,
            review.nonce.wholeMatch(of: /[0-9a-f]{48}/) != nil,
            (verb == .click && value == nil) || (verb == .type && value != nil)
        else { throw Failure.approval }
        let prefix = value.map { "Type “\($0)”" } ?? "Click"
        let role: NSAccessibility.Role = verb == .click ? .button : .textField
        let matches = view.elements.filter { row in
            cells[row.id]?.accessibilityRole() == role
                && review.description
                    == "\(prefix) → \(view.target) · \(row.role) “\(row.text)” (\(row.id))"
        }
        guard matches.count == 1 else { throw Failure.approval }
        return matches[0].id
    }

    func apply(
        _ action: Action, to desk: any AppKitExercise, gate: NativeGate, epoch: Int
    ) throws -> Receipt {
        let before = desk.writes
        guard desk.steps.indices.contains(before.count), desk.steps[before.count] == action.action,
            let id = action.target?.id, let cell = cells[id], cell.isAccessibilityEnabled()
        else { throw Failure.approval }
        try gate.check(epoch)
        switch action.action {
        case .click:
            guard cell.accessibilityRole() == .button,
                cell.isAccessibilitySelectorAllowed(#selector(NSCell.accessibilityPerformPress))
            else { throw Failure.approval }
            // NSButtonCell can return false after invoking its target. Check
            // the event and accessible state instead of retrying a press.
            _ = cell.accessibilityPerformPress()
            guard view.elements.first(where: { $0.id == id })?.text == desk.lastPressed
            else { throw Failure.evidence }
        case .type:
            guard let value = action.value, value == desk.fieldValue,
                cell.accessibilityRole() == .textField,
                cell.isAccessibilitySelectorAllowed(#selector(NSCell.setAccessibilityValue(_:)))
            else { throw Failure.approval }
            cell.setAccessibilityValue(value)
            guard cell.accessibilityValue() as? String == value else { throw Failure.evidence }
        default: throw Failure.approval
        }
        let after = try desk.inspect()
        guard desk.writes == before + [action.action], after.view.fingerprint != view.fingerprint
        else { throw Failure.evidence }
        return Receipt(.verified, "AppKit control readback")
    }
}
