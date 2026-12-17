import Foundation

extension CommandIntent {
    private static let questionLead =
        #"^(?:who|whose|which|what|when|where|why|how|is|are|was|were|has|have|can|could|does|did|do|would|will|tell\s+me|explain|describe)\b"#

    private static func questionBody(_ instruction: String) -> String {
        let text = requestBody(instruction.trimmingCharacters(in: .whitespacesAndNewlines))
        // Some speech recognizers end the invocation as a separate question.
        // Do not relax punctuation handling for named sites or input commands.
        let name = NSRegularExpression.escapedPattern(for: Brand.name)
        guard
            let prefix = text.range(
                of: "^" + name + #"[:?]\s+"#, options: [.regularExpression, .caseInsensitive]
            )
        else { return text }
        return requestBody(String(text[prefix.upperBound...]))
    }

    /// Keep the original draft for consent. Strip a spoken invocation so the
    /// engine can recognize the opening words of the question.
    package static func followupBody(_ instruction: String) -> String {
        let input = questionBody(instruction)
        guard input != instruction,
            input.range(of: questionLead, options: [.regularExpression, .caseInsensitive]) != nil
        else { return instruction }
        return input
    }

    /// A missing conversation target never grants permission to inspect the
    /// foreground window. Apply only after resolving explicit destinations.
    package static func needsPriorWorkspace(_ instruction: String) -> Bool {
        let input = questionBody(instruction)
        func matches(_ pattern: String) -> Bool {
            input.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        // Anchor these cues to the request itself. Dictated values can contain
        // arbitrary prose, including an entire question.
        if matches(
            #"^(?:(?:what|how)\s+about|what\s+else|and|(?:the\s+)?same\s+(?:question|for|about)|(?:tell\s+me|describe|explain)\s+more)\b"#
        ) || matches(#"^elaborate(?:\s+on\s+that)?[.?!]?$"#) {
            return true
        }
        guard matches(questionLead),
            !matches(
                #"\b(?:this|the\s+(?:current|front|active|visible))\s+(?:page|tab|app|window|screen|document|website|site|view)\b"#
            )
        else { return false }
        return matches(
            #"\b(?:it|its|they|them|their|he|she|him|her|his|those|that|instead|the\s+other|the\s+(?:next|previous|second)\s+one)\b"#
        )
    }
}
