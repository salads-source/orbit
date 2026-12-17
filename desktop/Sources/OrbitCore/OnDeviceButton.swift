import Foundation

/// Restrict a single named click on an Apple planning turn. This only
/// removes options from the existing schema. It cannot add an operation,
/// approve a proposal, or treat the page's response as verified.
enum NamedButton: Equatable {
    case offer(Int)
    case review
    case clarify

    init?(_ view: LocalInput) {
        guard view.role == .planner, view.landmark == nil, view.instruction.count <= 192 else {
            return nil
        }
        let goal = CommandIntent.requestBody(
            view.instruction.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let match = goal.wholeMatch(of: /(?i)click(?: +on)? +(.+?)[.!?]?/),
            match.1.count <= 108,
            !match.1.contains(
                /(?i)\b(?:and|then|also|or|before|after|until|if|unless|except|when|without|not|never|again|twice|times|repeat|each|every|both|all|instead|first|second|last|this|that|it)\b/
            ),
            match.1.wholeMatch(of: /[\p{L}\p{M}\p{N} "'“”‘’_\-]+/) != nil
        else { return nil }

        let object = match.1.lowercased()
        let verified = view.history.contains("click · VERIFIED")
        // A button can disappear after use. The engine's same-document
        // progress hint contains only words from the filtered request.
        // Require the whole label plus an independent click receipt. The
        // hint can only remove writes, never target a replacement control.
        if verified,
            let receipt = view.history.last(where: {
                $0.hasPrefix("Verified actions on this document: ")
            }),
            let previous = receipt.wholeMatch(
                of: /Verified actions on this document: click \(([^()]+)\)/),
            Self.matches(object, label: String(previous.1).lowercased(), button: true)
        {
            self = .review
            return
        }
        // Compare the whole phrase, including optional English framing.
        // A page can contain both "Save" and "Save button". In that case
        // neither interpretation is unique. Count duplicates before vetoes.
        let otherRoles: Set<String> = [
            "link", "axlink", "menuitem", "axmenuitem", "tab", "checkbox", "switch", "radio",
            "axmenubutton", "axmenuitemcheckbox", "axcheckbox", "axradiobutton",
        ]
        let matches = view.controls.filter { (item: LocalInput.Control) -> Bool in
            let role = item.role.lowercased()
            let button = role == "button" || role == "axbutton"
            guard button || otherRoles.contains(role) else { return false }
            let label = item.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return Self.matches(object, label: label, button: button)
        }
        guard matches.count == 1, let control = matches.first,
            ["button", "axbutton"].contains(control.role.lowercased())
        else { return nil }

        if verified {
            self = .review
        } else if view.history.contains(where: { $0.hasPrefix("click · ") })
            || !view.actions.contains("click") || view.omittedClicks?.contains(control.number) == true
        {
            self = .clarify
        } else {
            self = .offer(control.number)
        }
    }

    private static func matches(_ object: String, label: String, button: Bool) -> Bool {
        guard (1...96).contains(label.count), object.contains(label) else { return false }
        let names: [String] = [label, "\"\(label)\"", "“\(label)”", "'\(label)'", "‘\(label)’"]
        for name in names {
            if object == name || object == "the \(name)" { return true }
            if button && (object == "\(name) button" || object == "the \(name) button") {
                return true
            }
        }
        return false
    }

    func permits(_ verb: String, at number: Int) -> Bool {
        if verb == "ask_user" { return true }
        switch self {
        case .offer(let target): return verb == "click" && number == target
        case .review: return verb == "finish" || verb == "read"
        case .clarify: return false
        }
    }

    var guidance: String {
        switch self {
        case .offer:
            "The user requested one named button. Propose only that click if the exact visible label matches the request. Otherwise ask for clarification."
        case .review:
            "The click was verified. Review the current result. Finish if it satisfies the request, read if needed, or ask if uncertain. Do not click again."
        case .clarify:
            "The requested control is unavailable or a prior attempt is uncertain. Ask for clarification."
        }
    }
}
