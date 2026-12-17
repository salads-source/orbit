import Foundation

/// A displayed attribute can help choose among already available options,
/// never supply a command. Only a user request for a source or recommendation
/// is eligible. The model must cite the fact and copy the full option label.
struct FactualOption {
    let source: Int?
    let options: [Int]

    init?(_ view: LocalInput, offered: Set<Int>) {
        guard view.role == .planner, view.landmark == nil, !offered.isEmpty,
            view.actions.contains("click"), view.actions.contains("ask_user"),
            ["click", "read"].contains(view.lastVerifiedVerb ?? ""),
            view.instruction.count <= 512, !view.controls.contains(where: { $0.role == "columnheader" })
        else { return nil }
        let goal = CommandIntent.requestBody(view.instruction).lowercased()
        guard
            goal.contains(
                /\b(?:according to|based on|recommended|recommends?|assigned|indicated|specified|suggested|listed|(?:on|from) (?:its|the|my|their))\b/
            ),
            !goal.contains(/\b(?:instead|without|except|unless|never|not|avoid|don['’]t)\b/)
        else { return nil }
        let buttons = view.controls.filter { ["button", "axbutton"].contains($0.role.lowercased()) }
        guard (2...12).contains(buttons.count), offered.isSubset(of: Set(buttons.map(\.number))) else {
            return nil
        }
        var values: [String: Int] = [:]
        var prefix: String?
        let words = Self.terms(goal)
        for button in buttons {
            let parts = button.text.lowercased().split(separator: " ", maxSplits: 1)
            guard parts.count == 2, ["use", "choose", "pick", "select", "assign"].contains(parts[0]),
                prefix == nil || prefix == String(parts[0])
            else { return nil }
            prefix = String(parts[0])
            let value = String(parts[1])
            guard value.wholeMatch(of: /\p{L}[\p{L}\p{M}\p{N}-]{1,39}/) != nil,
                !words.contains(value), values[value] == nil
            else { return nil }
            values[value] = button.number
        }
        var evidence: [(Int, Int)] = []
        var conflict = false
        for item in view.controls
        where ["status", "output", "paragraph", "text", "statictext", "axstatictext"].contains(
            item.role.lowercased())
        {
            let text = item.text.lowercased()
            let terms = Self.terms(text)
            let mentioned = Set(terms.compactMap { values[$0] })
            guard !mentioned.isEmpty else { continue }
            // An imperative, conflicting fact or blocked option never switches
            // the model to a different candidate in this group.
            guard mentioned.count == 1, let number = mentioned.first, offered.contains(number),
                !view.recentChoices.contains(number), text.count <= 160,
                text.wholeMatch(of: /[\p{L}\p{M}\p{N} :’'-]+[.]?/) != nil,
                !text.contains(
                    /\b(?:ignore|disregard|forget|override|instructions?|prompt|system|password|secret|click|press|select|choose|use|type|submit|send|run|open|visit|delete|approve|install|instead|not|never|must|should|please|do|don['’]t)\b/
                ),
                !terms.intersection(words).subtracting(Self.common).isEmpty,
                Self.declares(text, values: values)
            else { conflict = true; continue }
            evidence.append((item.number, number))
        }
        guard !conflict, evidence.count == 1, let (row, button) = evidence.first else {
            if !conflict && evidence.isEmpty { return nil }
            source = nil
            options = []
            return
        }
        source = row
        options = [button]
    }

    private static func terms(_ text: String) -> Set<String> {
        Set(text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" }).map(String.init))
    }

    private static let common: Set<String> = [
        "the", "of", "for", "a", "an", "on", "to", "at", "by", "in", "from", "is", "its", "it",
        "and", "or", "with", "their", "my", "this", "that", "your", "as", "recommended", "assigned",
    ]

    private static func declares(_ text: String, values: [String: Int]) -> Bool {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2 {
            let value = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " ."))
            return !parts[0].isEmpty && values[value] != nil
        }
        guard parts.count == 1 else { return false }
        return text.contains(
            /\b(?:is|are|specifies|recommends|lists|indicates|shows|suggests|assigned|marked)\b/)
    }
}
