import Foundation

/// An explicit request to move in one direction and report a visible fact.
/// This can narrow a planner's choices, never grant input or select a link.
struct ScrollReading {
    let direction: String
    let operations: [String]
    private let controls: [LocalInput.Control]
    private let request: String
    private let relatedRows: [Int]

    init?(_ view: LocalInput) {
        guard view.role == .planner, ["chrome", "playwright"].contains(view.source),
            Set(view.actions).isSuperset(of: ["scroll", "read", "ask_user"])
        else { return nil }
        let original = CommandIntent.requestBody(
            view.instruction.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        )
        request = original.lowercased()
        guard let match = request.firstMatch(of: /^scroll (?:(?:this |the )?page )?(up|down)\b/),
            request.contains(
                /\b(?:tell me|give me|report|read out|what|which|who|where|when|how much)\b/),
            !request.contains(
                /\b(?:click|press|tap|type|enter|submit|fill|choose|select|toggle|send|buy|pay|delete|edit|save|copy|paste|share|download|follow|navigate|visit|summari[sz]e|compare|explain|calculate)\b/
            ),
            !request.contains(/\b(?:and|then|to|please) (?:open|close|scroll|go|switch)\b/)
        else { return nil }

        direction = String(match.1)
        // The engine retains an explicit landmark only after the first
        // verified scroll. Don't mistake a similar item in the initial
        // viewport for a uniquely named or quoted subject.
        var current = view
        if view.landmark == nil, let subject = Self.explicitSubject(original) {
            current.landmark = subject
        }
        let visible = !current.matchingControls.isEmpty
        if current.landmark == nil, let rows = Self.labelEvidence(request, in: view.controls) {
            controls = rows
            relatedRows = rows.map(\.number)
        } else {
            controls = view.controls
            relatedRows = current.matchingControls
        }
        var choices = ["ask_user"]
        if !visible { choices.append("scroll") }
        if (current.landmark == nil || visible) && !controls.isEmpty {
            if view.lastVerifiedVerb == "read" {
                if view.actions.contains("finish") { choices.append("finish") }
            } else {
                choices.append("read")
            }
        }
        operations = choices
    }

    /// For a bounded "until you see the …" locator, a related link is
    /// insufficient. Require contiguous words in content, including every
    /// number. The final word may describe the value rather than the label.
    /// Permit either the labeled row or a separate value immediately below.
    private static func labelEvidence(_ goal: String, in rows: [LocalInput.Control])
        -> [LocalInput.Control]?
    {
        guard
            let match = goal.firstMatch(
                of:
                    /\buntil (?:you )?(?:see|locate|find|reach) (?:the |an? )?([\p{L}\p{N}'’-]+(?: [\p{L}\p{N}'’-]+){1,5}?),? (?:and )?(?:then )?(?:tell me|report|read out|give me)\b/
            )
        else { return nil }
        func words(_ text: String) -> [Substring] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }
        }
        let terms = words(String(match.1))
        guard terms.count >= 2, Set(terms).isDisjoint(with: ["and", "or", "not", "except"])
        else { return nil }
        let count =
            terms.count > 2 && terms.last?.contains(where: \.isNumber) == false
            ? terms.count - 1 : terms.count
        let label = terms.prefix(count)
        let content: Set<String> = [
            "text", "paragraph", "heading", "statictext", "label", "cell", "gridcell", "rowheader",
            "columnheader", "status", "output", "listitem", "term", "definition",
        ]
        var evidence: [LocalInput.Control] = []
        var previousWasLabel = false
        for row in rows {
            guard content.contains(row.role.lowercased()) else {
                previousWasLabel = false
                continue
            }
            let tokens = words(row.text)
            let matches = tokens.indices.contains { tokens[$0...].starts(with: label) }
            let separateValue = previousWasLabel && !row.text.contains(": ")
            if matches || separateValue { evidence.append(row) }
            previousWasLabel = tokens.elementsEqual(label) || tokens == terms
        }
        return evidence
    }

    private static func explicitSubject(_ goal: String) -> String? {
        let names = goal.matches(
            of:
                /(?i:\b(?:find|locate|see|reach|until|to|for) )(?:["“]([^"“”]{2,120})["”]|([A-Z][\w’-]+(?: [A-Z][\w’-]+)+))/
        )
        guard names.count == 1, let name = names.first, let subject = name.1 ?? name.2
        else { return nil }
        return String(subject)
    }

    var instructions: String {
        if operations == ["ask_user", "scroll"] {
            return
                "The named item is not visible yet. Choose scroll to keep looking \(direction). Leave the quote empty."
        }
        let hint =
            relatedRows.isEmpty
            ? "" : "Check rows \(Array(relatedRows.prefix(8))) for the requested value. "
        return hint + """
            The user wants a fact from this page. Only visible text can answer. \
            Check whether the requested value is visible now. A related link, heading, \
            or a value about a different subject is insufficient. If the answer is still \
            missing, choose scroll to look farther \(direction). When present, choose read \
            to verify it, then finish once verified. Quote just the value without its field \
            label. Preserve punctuation and spacing. If ambiguous, choose ask_user.
            """
    }

    func step(operation: String, quote: String) -> LocalReply.Step {
        let question = LocalReply.Step(
            verb: "ask_user", element: 0, entry: "",
            message: "I couldn’t verify the requested value in the visible text. What should I look for?"
        )
        guard operations.contains(operation) else { return question }
        switch operation {
        case "scroll":
            return .init(
                verb: "scroll", element: 0, entry: direction,
                message: "Scroll \(direction) to look for the requested information.")
        case "read":
            return .init(
                verb: "read", element: 0, entry: "", message: "Check the visible text for the answer.")
        case "finish":
            let value = quote.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...512).contains(value.unicodeScalars.count),
                let pattern = try? NSRegularExpression(
                    pattern: #"\b"# + NSRegularExpression.escapedPattern(for: value) + #"\b"#,
                    options: [.useUnicodeWordBoundaries, .caseInsensitive])
            else { return question }
            for item in controls {
                guard
                    let match = pattern.firstMatch(
                        in: item.text, range: NSRange(item.text.startIndex..., in: item.text)),
                    let range = Range(match.range, in: item.text)
                else { continue }
                var answer = String(item.text[range])
                // Small models sometimes copy a complete "field: value" row.
                // Strip only a label the user named and explicitly excluded.
                if request.contains(/\b(?:only|just)\b/),
                    let separator = answer.range(of: ": "), separator.upperBound < answer.endIndex,
                    request.contains(answer[..<separator.lowerBound].lowercased())
                {
                    answer = String(answer[separator.upperBound...])
                }
                return .init(verb: "finish", element: 0, entry: "", message: answer)
            }
            return question
        default: return question
        }
    }
}
