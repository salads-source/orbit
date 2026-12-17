import Foundation

/// A bounded, validated list of explicit destinations. The sentence parser
/// accepts only final user input. Typed proposals require separate review.
public struct OrderedCommand: Equatable, Sendable {
    public struct Step: Equatable, Sendable {
        public let destination: CommandIntent
        public let title: String
        public let explicitURL: Bool
        public let instruction: String?
    }

    public let steps: [Step]
    private static let invalid = UserIssue(
        "Name each destination, for example “In Calculator, read the display, then open example.org and summarise the page.”"
    )
    private static let separator =
        #"(?:[,.;]\s*|\s+)(?:and\s+)?then(?:\s+|,\s*)(?=(?:please\s+)?(?:open|launch|start|visit|go\s+to|browse\s+to|navigate\s+to|switch\s+to|in|on|at)\s+)"#

    /// Return nil for a normal single-destination command. A routing error
    /// must never degrade into an instruction against the frontmost window.
    public static func parse(_ userText: String) throws -> OrderedCommand? {
        let text = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.unicodeScalars.count <= 4096 else { throw invalid }
        let candidates = try NSRegularExpression(pattern: separator, options: .caseInsensitive)
            .matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !candidates.isEmpty else { return nil }
        let quotes = try quotedRanges(in: text)
        let boundaries = candidates.compactMap { Range($0.range, in: text) }.filter { boundary in
            !quotes.contains { $0.contains(boundary.lowerBound) }
        }
        guard !boundaries.isEmpty else { return nil }
        guard boundaries.count < 8 else { throw UserIssue("Use up to eight destinations per command.") }

        var start = text.startIndex
        var steps: [Step] = []
        for end in boundaries + [text.endIndex..<text.endIndex] {
            let clause = String(text[start..<end.lowerBound])
                .trimmingCharacters(
                    in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ",;")))
            start = end.upperBound
            steps.append(
                try step(
                    CommandIntent.parse(clause), explicitURL: clause.contains(":"),
                    hasNext: end.lowerBound != text.endIndex))
        }
        return OrderedCommand(steps: steps)
    }

    private init(steps: [Step]) { self.steps = steps }

    /// A named Live site is a shortcut for a single destination. Test for
    /// other tools using the same quote boundaries as ordered commands.
    /// Never return stripped or reformatted words to use as an instruction.
    package static func requiresToolReview(_ request: String) throws -> Bool {
        func needsReview(_ body: String) -> Bool {
            TaskOutline.needsDestinations(body) || TaskOutline.requestsDraft(body)
        }
        guard needsReview(request) else { return false }
        let quotes = try quotedRanges(in: request)
        guard !quotes.isEmpty else { return true }
        var outside = ""
        var start = request.startIndex
        for quote in quotes {
            outside += request[start..<quote.lowerBound]
            outside += "…"
            start = quote.upperBound
        }
        outside += request[start...]
        return needsReview(outside)
    }

    /// Validate independent fields. An instruction stays opaque and can
    /// neither supply a second destination nor be parsed into more steps.
    public init(destinations: [CommandIntent]) throws {
        guard (1...8).contains(destinations.count) else { throw Self.invalid }
        steps = try destinations.enumerated().map { index, destination in
            try Self.step(destination, explicitURL: true, hasNext: index + 1 < destinations.count)
        }
    }

    private static func step(_ destination: CommandIntent, explicitURL: Bool, hasNext: Bool) throws
        -> Step
    {
        let title: String
        let instruction: String?
        switch destination {
        case .application(let name, let action):
            guard try CommandIntent.applicationName(name) == name else { throw invalid }
            let mail = CommandIntent.isMailAlias(name)
            guard
                mail
                    || name.range(
                        of:
                            #"^(?:the|an?|this|that|it|my|another|current|next|previous|first|last|same)\b"#,
                        options: [.regularExpression, .caseInsensitive]) == nil
            else { throw invalid }
            title = mail ? "Mail" : name
            instruction = action
        case .website(let url, let action):
            guard try CommandIntent.website(url) == url,
                let parts = URLComponents(string: url), let host = parts.host
            else { throw invalid }
            title = host + (parts.port.map { ":\($0)" } ?? "")
            instruction = action
        case .demo, .current, .followup: throw invalid
        }
        if let instruction {
            guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                instruction.unicodeScalars.count <= 4096, CommandIntent.control(instruction) == nil,
                !instruction.unicodeScalars.contains(where: {
                    CharacterSet.controlCharacters.contains($0) && !$0.properties.isWhitespace
                })
            else { throw invalid }
            // Do not treat an unquoted phrase being entered into a text
            // field as permission for an additional application or site.
            if hasNext,
                let verb = instruction.range(
                    of: #"\b(?:type|enter|paste|copy|write|insert|replace|fill|dictate)\b"#,
                    options: [.regularExpression, .caseInsensitive]),
                try quotedRanges(in: instruction).allSatisfy({ $0.lowerBound < verb.upperBound })
            {
                throw UserIssue("Put text to enter in quotes before naming the next destination.")
            }
        }
        return Step(
            destination: destination, title: title, explicitURL: explicitURL, instruction: instruction)
    }

    package static func quotedRanges(in text: String) throws -> [Range<String.Index>] {
        let pairs: [Character: Character] = [
            "\"": "\"", "'": "'", "“": "”", "‘": "’", "\u{60}": "\u{60}",
        ]
        var ranges: [Range<String.Index>] = []
        var quote: (String.Index, Character)?
        var escaped = false
        for index in text.indices {
            let char = text[index]
            if escaped { escaped = false; continue }
            if char == "\\" { escaped = true; continue }
            if (char == "'" || char == "’"), index > text.startIndex,
                text[text.index(before: index)].isLetter,
                text.index(after: index) < text.endIndex,
                text[text.index(after: index)].isLetter
            {
                continue
            }
            if let (start, close) = quote {
                if char == close {
                    ranges.append(start..<text.index(after: index))
                    quote = nil
                }
            } else if let close = pairs[char] {
                quote = (index, close)
            }
        }
        guard quote == nil else {
            throw UserIssue("Close the quotation before naming another destination.")
        }
        return ranges
    }
}

extension CommandIntent {
    /// Conservative aliases for the system Mail app. No URL handlers.
    public static func isMailAlias(_ name: String) -> Bool {
        name.range(
            of:
                #"^(?:(?:my|the)\s+)?(?:apple mail|mail|e-?mail|inbox|mailbox|(?:e-?mail|mail)\s+inbox)(?:\s+app)?$"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }
}
