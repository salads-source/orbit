import Foundation

extension LocalInput.Control {
    var isBrowserTextField: Bool {
        ["textbox", "searchbox", "input", "textarea"].contains(role.lowercased())
    }
}

/// A single explicitly requested browser Enter. There is no "focused field"
/// fallback. The engine checks the live element and confirms each write.
enum BrowserEnter: Equatable {
    case type(Int, String)
    case press(Int)
    case review
    case clarify

    init?(_ view: LocalInput) {
        guard view.role == .planner, ["playwright", "chrome"].contains(view.source) else { return nil }
        let goal = CommandIntent.requestBody(view.instruction.trimmingCharacters(in: .whitespaces))
        guard goal.contains(/(?i)\b(?:press|hit) (?:the )?(?:enter|return)\b/) else { return nil }
        self = .clarify
        guard view.actions.contains("ask_user"), (1...512).contains(goal.count),
            !goal.localizedCaseInsensitiveContains("[redacted]"),
            !goal.contains(
                /(?i)\b(?:never|not|without|unless|except|avoid|if|instead|twice|again|repeat|both|each|every|or|don['’]t)\b/
            ),
            let request = Self.parse(goal)
        else { return }

        // Even when the form disappears or its capabilities change, a
        // recorded keypress must never lead to retyping or resubmission.
        if view.history.contains(where: { $0.hasPrefix("press · ") }) {
            let expected =
                request.value == nil ? ["press · VERIFIED"] : ["type · VERIFIED", "press · VERIFIED"]
            if view.history.starts(with: expected), view.actions.contains("finish"),
                view.history.last?.hasPrefix("Last write verified on ") == true
            {
                self = .review
            }
            return
        }
        guard view.actions.contains("press") else { return }
        let fields = view.controls.filter {
            guard $0.isBrowserTextField else { return false }
            let label = Self.fieldName($0.text.components(separatedBy: ": ")[0])
            return label == request.field
                || (request.field == "search"
                    && ($0.role.lowercased() == "searchbox" || label.starts(with: "search ")))
        }
        guard fields.count == 1, let field = fields.first,
            !field.text.localizedCaseInsensitiveContains("[redacted]")
        else { return }
        if let value = request.value {
            if view.history.isEmpty {
                if view.actions.contains("type") { self = .type(field.number, value) }
                return
            }
            guard view.lastVerifiedVerb == "type",
                view.history.last?.hasPrefix(
                    "Last write verified on control \(field.number). Changed controls: ") == true,
                view.changedControls?.contains(field.number) == true,
                let split = field.text.range(of: ": "),
                field.text[split.upperBound...] == value
            else { return }
        } else if !view.history.isEmpty {
            return
        }
        self = .press(field.number)
    }

    private static func fieldName(_ field: String) -> String {
        let punctuation = CharacterSet(charactersIn: " .…:?!")
        return field.lowercased().trimmingCharacters(in: punctuation)
            .replacingOccurrences(of: #"^the "#, with: "", options: .regularExpression)
            .replacingOccurrences(
                of: #" (?:text ?field|text ?box|text ?area|field|box|input|bar)$"#,
                with: "", options: .regularExpression
            )
            .trimmingCharacters(in: punctuation)
    }

    private static func parse(_ goal: String) -> (field: String, value: String?)? {
        let field: String
        var value: String?
        if let single = goal.wholeMatch(
            of: /(?i)(?:press|hit) (?:the )?(?:enter|return)(?: key)? (?:in|on|inside) (.+?)[.!?]?/
        ) {
            field = String(single.1)
        } else if let pair = goal.wholeMatch(
            of:
                /(?i)(?:type|enter) (.+?) (?:into|in) (.+?)(?:[,;.] ?| )(?:(?:and )?then |and )?(?:press|hit) (?:the )?(?:enter|return)(?: key)?[.!?]?/
        ) {
            field = String(pair.2)
            var text = String(pair.1)
            if let match = text.wholeMatch(of: /"([^"]+)"|“([^”]+)”|'([^']+)'/),
                let literal = match.1 ?? match.2 ?? match.3
            {
                text = String(literal)
            }
            guard !text.contains(/(?i)\b(?:then|and|hit|press|submit|click)\b/),
                !text.contains(where: \.isNewline)
            else { return nil }
            value = text
        } else {
            return nil
        }
        let name = fieldName(field)
        guard name.wholeMatch(of: /[\p{L}\p{N}][\p{L}\p{M}\p{N} '_’-]{0,79}/) != nil,
            !name.contains(/\b(?:then|and|hit|press|submit|click)\b/)
        else { return nil }
        return (name, value)
    }

    var instructions: String {
        switch self {
        case .type:
            return
                "First propose typing only the exact text requested, without quotation marks. The user will review it before any keypress. Ask if uncertain."
        case .press:
            return
                "Propose the requested Enter key on the identified text field once. Both Enter and Return mean Enter. This may submit a form. Ask if uncertain."
        case .review:
            return
                "The engine verified the requested keypress. Check for the effect in the current view. The form may have cleared or disappeared. Finish by reporting the verified keypress, without claiming any further result. Ask if uncertain. Do not repeat it."
        case .clarify:
            return
                "Ask the user to specify one visible field and confirm the intended action. No keypress is available."
        }
    }
}
