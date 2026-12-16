import Foundation

extension LocalInput {
    var lastVerifiedVerb: String? {
        for record in history.reversed() {
            let parts = record.components(separatedBy: " · ")
            if parts.count == 2, parts[1] == "VERIFIED", actions.contains(parts[0]) {
                return parts[0]
            }
        }
        return nil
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
