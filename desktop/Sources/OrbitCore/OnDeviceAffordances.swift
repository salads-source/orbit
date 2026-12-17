import Foundation

extension LocalInput {
    /// Limit an explicit first-turn choice to a visible option or a question.
    /// Only the model interprets the criterion. Nothing here selects a control.
    var isChoiceRequest: Bool {
        guard role == .planner, history.isEmpty, landmark == nil,
            actions.contains("click"), actions.contains("ask_user")
        else { return false }
        return instruction.range(
            of: #"^\s*(?:(?:can|could|would) you )?(?:please )?(?:choose|pick|select)\s+"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Check a selected row against a separately generated label.
    /// Duplicate, empty or long labels need the ordinary numbered view.
    func distinctLabels(_ rows: [Int]) -> Bool {
        guard (2...12).contains(rows.count) else { return false }
        var seen = Set<String>()
        for number in rows {
            guard number > 0, number <= controls.count else { return false }
            let value = controls[number - 1].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty || value.count > 96 || !seen.insert(value.lowercased()).inserted {
                return false
            }
        }
        return true
    }

    func confirmsLabel(_ label: String, number: Int) -> Bool {
        guard number > 0, number <= controls.count else { return false }
        let value = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty
            && controls[number - 1].text
                .trimmingCharacters(in: .whitespacesAndNewlines) == value
    }

    var reviewingChange: Bool {
        guard role == .planner, actions.contains("finish"), let verb = lastVerifiedVerb else {
            return false
        }
        return ["click", "type", "select", "press"].contains(verb) && searchPair == nil
    }

    var canChooseLandmark: Bool {
        role == .planner && landmark == nil && actions.contains("scroll")
            && ["playwright", "chrome"].contains(source) && !reviewingChange && searchPair == nil
    }

    var matchingControls: [Int] {
        guard let landmark, !landmark.isEmpty else { return [] }
        let literal = NSRegularExpression.escapedPattern(for: landmark)
        guard
            let phrase = try? NSRegularExpression(
                pattern: #"\b"# + literal + #"\b"#,
                options: [.useUnicodeWordBoundaries, .caseInsensitive])
        else { return [] }
        return controls.compactMap {
            phrase.firstMatch(in: $0.text, range: NSRange($0.text.startIndex..., in: $0.text)) != nil
                ? $0.number : nil
        }
    }

    /// A field echo isn't a result. Narrow a read only when a single other row
    /// shows the user's term. This does not establish successful completion.
    func resultRows(containing value: String) -> [Int] {
        guard includesLiteral(value) else { return [] }
        let inputs: Set<String> = [
            "input", "textarea", "textbox", "searchbox", "axtextfield", "axtextarea",
            "axsearchfield", "combobox", "spinbutton", "axcombobox", "select", "password",
        ]
        return controls.compactMap {
            !inputs.contains($0.role.lowercased()) && $0.text.localizedCaseInsensitiveContains(value)
                ? $0.number : nil
        }
    }

    var lastVerifiedVerb: String? {
        for record in history.reversed() {
            let parts = record.components(separatedBy: " · ")
            if parts.count == 2, parts[1] == "VERIFIED", actions.contains(parts[0]) {
                return parts[0]
            }
        }
        return nil
    }

    /// A fresh change summary can follow the last action in the model context.
    /// Only exact execution records count as evidence of a read.
    var answeringFromRead: Bool {
        guard role == .planner, actions.contains("finish"),
            let verb = lastVerifiedVerb, verb == "read" || verb == "extract"
        else { return false }
        return requestsSearch
            || actions.allSatisfy {
                ["read", "extract", "highlight", "wait", "ask_user", "finish"].contains($0)
            }
    }

    var requestsHighlight: Bool {
        instruction.range(
            of: #"\b(highlight|point out|outline|mark the location|show me where)\b"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A single explicitly labelled search pair can constrain a small model.
    /// Recompute from the current view each time. Never pick the first of several.
    struct Search {
        let field: Int
        let button: Int
        let value: String
    }

    var requestsSearch: Bool {
        instruction.range(
            of: #"^\s*(?:(?:can|could|would) you )?(?:please )?(?:search(?: for)?|look up)\s+"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    var searchPair: Search? {
        guard requestsSearch, actions.contains("type"), actions.contains("click") else { return nil }
        let fields = controls.filter { control in
            ["textbox", "searchbox", "axtextfield", "input"].contains(control.role.lowercased())
                && (control.text.lowercased() == "search"
                    || control.text.lowercased().hasPrefix("search: "))
        }
        let buttons = controls.filter { control in
            ["button", "axbutton"].contains(control.role.lowercased())
                && control.text.lowercased() == "search"
        }
        guard fields.count == 1, buttons.count == 1 else { return nil }
        return Search(
            field: fields[0].number, button: buttons[0].number,
            value: String(fields[0].text.dropFirst("search: ".count)))
    }

    func includesLiteral(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && instruction.contains(value)
    }
}
