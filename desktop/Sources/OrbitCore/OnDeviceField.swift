import Foundation

/// Constrain an outstanding field named next to one literal in the user's own
/// request. A label alone cannot supply a value. This never creates permission,
/// chooses a substitute field or repeats an earlier write.
struct QuotedField: Equatable {
    let number: Int
    let value: String

    init?(_ query: LocalInput) {
        guard query.role == .planner, ["chrome", "playwright"].contains(query.source),
            query.actions.contains("type"), query.actions.contains("ask_user"),
            query.landmark == nil, !query.requestsHighlight,
            !query.history.contains(where: { $0.hasPrefix("type · ") }),
            (1...512).contains(query.instruction.count)
        else { return nil }
        let goal = CommandIntent.requestBody(query.instruction.trimmingCharacters(in: .whitespaces))
        guard
            !goal.contains(
                /(?i)\b(?:never|not|without|unless|except|avoid|if|instead|before|after|or|don['’]t|skip|ignore|example|preview)\b/
            ),
            !goal.contains(
                /(?i)^(?:how|does|did|can|why|which|what|where|when|would|tell|describe|explain|show|compare|read)\b/
            ),
            !goal.localizedCaseInsensitiveContains("[redacted]"),
            let pair = goal.wholeMatch(
                of: /([^"\r\n“”]+)(?:"([^"\r\n“”]{1,96})"|“([^"\r\n“”]{1,96})”)[.!]?/),
            let literal = pair.2 ?? pair.3, !literal.hasPrefix(" "), !literal.hasSuffix(" "),
            !literal.contains(/[\p{C}<>]/)
        else { return nil }
        let prefix = String(pair.1).trimmingCharacters(in: .whitespaces).lowercased()
        let candidates = query.controls.filter { field in
            guard field.isBrowserTextField else { return false }
            let label = field.text.trimmingCharacters(in: .whitespaces).lowercased()
            guard label.wholeMatch(of: /[\p{L}\p{N}][\p{L}\p{N}\p{M} _-]{0,63}/) != nil else {
                return false
            }
            // Whole visible field label only. A displayed existing value or a
            // shorter substring of a different label must not authorize edits.
            for article in ["", "the "] {
                if prefix.hasSuffix(" with " + article + label) { return true }
                if prefix == "set " + article + label + " to"
                    || prefix == "fill " + article + label + " with"
                {
                    return true
                }
            }
            return false
        }
        guard candidates.count == 1, let field = candidates.first else { return nil }
        let label = field.text.trimmingCharacters(in: .whitespaces).lowercased()
        guard
            !query.controls.contains(where: {
                $0.number != field.number && $0.isBrowserTextField
                    && $0.text.lowercased().hasPrefix(label + ":")
            })
        else { return nil }
        number = field.number
        value = String(literal)
    }
}
