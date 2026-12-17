import Foundation

/// These are local controls for the reader. Any instruction that requires
/// judgment is passed to the separate, reviewed text planner, never executed.
package enum PDFCommand: Equatable, Sendable {
    package enum Coverage: Sendable {
        case page, document
    }

    case move(Int), jump(Int), last
    case exact(String, coverage: Coverage = .page)
    case passage(String, coverage: Coverage = .page)
    case question(String, coverage: Coverage = .page)
    case close, focus, export

    /// Being on the screen does not make the reader the listener for every
    /// conversation. A free-form question must name Orbit or the document.
    package static func recognizesSpeech(_ input: String, pinned: Bool, spoken: String) -> Bool {
        guard let command = try? parse(input, pinned: pinned) else { return false }
        guard case .question = command else { return true }
        let flags: String.CompareOptions = [.regularExpression, .caseInsensitive]
        let name = NSRegularExpression.escapedPattern(for: Brand.name)
        let prefix = #"^\s*(?:(?:okay|ok|hey|hi|hello)[,!\s.]+)?"# + name + #"[,!:\s.]+"#
        return spoken.range(of: prefix, options: flags) != nil
            || input.range(of: #"\b(?:pdf|reader|document|pages?|passage)\b"#, options: flags) != nil
    }

    package static func parse(_ input: String, pinned: Bool) throws -> Self? {
        guard input.utf8.count <= 16_384 else { return nil }
        var text = CommandIntent.requestBody(input.trimmingCharacters(in: .whitespacesAndNewlines))
        let flags: String.CompareOptions = [.regularExpression, .caseInsensitive]
        func remove(_ expression: String) -> Bool {
            guard let match = text.range(of: expression, options: flags) else { return false }
            text.removeSubrange(match)
            return true
        }
        _ = remove(#"(?:\s+please)?[.!?]?$"#)
        let original = text
        // Current page by default. Never expand the disclosure because a
        // phrase inside quotation marks happens to mention an entire PDF.
        let whole = remove(
            #"^(?:(?:across|throughout)\s+(?:(?:this|the|my)\s+)?(?:(?:whole|entire)\s+)?(?:pdf|document|all pages)|(?:in|for|on)\s+(?:(?:the|this|my)\s+)?(?:whole|entire|full)\s+(?:pdf|document))[,:]?\s+"#
        )
        let direct =
            whole
            || remove(#"^(?:in|on|for)\s+(?:(?:the|this|my)\s+)?(?:pdf(?:\s+reader)?|reader)[,:]?\s+"#)
            || (pinned && remove(#"^(?:in|on|for)\s+this\s+(?:page|document)[,:]?\s+"#))
        let explicit =
            !text.contains(where: { "\"“”‘’'".contains($0) })
            && text.range(
                of:
                    #"\b(?:(?:entire|whole|full) (?:pdf|document)|(?:across|throughout) (?:the|my|this) (?:pdf|document)|all (?:the )?pages)\b"#,
                options: flags) != nil
        let coverage: Coverage = whole || explicit ? .document : .page
        let command = text.lowercased()
        if [
            "show pdf", "show the pdf", "back to the pdf", "back to my pdf", "return to the pdf",
            "show reader",
        ].contains(command) {
            return .focus
        }
        if ["close pdf", "close the pdf", "close this pdf", "close reader", "close the reader"].contains(
            command)
        {
            return .close
        }
        if ["save a pdf copy", "save the highlighted pdf", "export pdf copy", "save a highlighted copy"]
            .contains(command)
        {
            return .export
        }
        let context =
            direct || pinned
            || command.range(
                of: #"\b(?:this|the|my|whole|entire|full) pdf\b"#, options: .regularExpression) != nil
        guard context else { return nil }
        if command.range(
            of:
                #"^(?:scroll|page)(?: (?:this|the|my) pdf)? down(?: (?:one|a) page)?$|^(?:go to (?:the )?)?next page$"#,
            options: .regularExpression) != nil
        {
            return .move(1)
        }
        if command.range(
            of:
                #"^(?:scroll|page)(?: (?:this|the|my) pdf)? up(?: (?:one|a) page)?$|^(?:go to (?:the )?)?(?:previous|prior) page$"#,
            options: .regularExpression) != nil
        {
            return .move(-1)
        }
        if remove(#"^(?:(?:go|jump|skip|turn|scroll)\s+to\s+(?:the\s+)?)?page\s+"#) {
            let numbers = [
                "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
            ]
            if let index = numbers.firstIndex(of: text.lowercased()) { return .jump(index + 1) }
            if let number = Int(text), (1...128).contains(number) { return .jump(number) }
            throw UserIssue("Give a single page number.")
        }
        if ["first page", "go to the first page", "go to the top"].contains(command) { return .jump(1) }
        if ["last page", "go to the last page", "go to the end"].contains(command) { return .last }
        if ["remove highlights", "clear my highlights", "undo all highlights"].contains(command) {
            throw UserIssue("Choose Discard in PDF Reader to remove unsaved highlights.")
        }
        if remove(#"^(?:highlight|mark|underline)\s+"#) {
            guard !command.hasPrefix("underline ") else {
                throw UserIssue("The reader can add highlights. Underlining isn’t available.")
            }
            guard !text.isEmpty, text.count <= 1024,
                text.rangeOfCharacter(from: .controlCharacters) == nil
            else {
                throw UserIssue("Use a short phrase or describe a passage on one page.")
            }
            if let start = text.first,
                let end = ["\"": "\"", "“": "”", "'": "'", "‘": "’"][String(start)]
            {
                let quote = String(text.dropFirst().dropLast())
                guard text.hasSuffix(end), !quote.contains(end), (1...256).contains(quote.count) else {
                    throw UserIssue("Give one matching quote of up to 256 characters.")
                }
                return .exact(quote, coverage: coverage)
            }
            return .passage(text, coverage: coverage)
        }
        // Never describe a different page using the current page as evidence.
        // Leave explicit app, screen and website requests to Automatic.
        let elsewhere =
            command.range(
                of:
                    #"\b(?:screen|display|window|tab|website|online|app|mail|inbox|browser|desktop|finder|folder)\b|https?://"#,
                options: .regularExpression) != nil
        let aboutPDF =
            direct
            || command.range(
                of: #"\b(?:this (?:document|page|pdf)|(?:the|whole|entire|full) pdf|this passage)\b"#,
                options: .regularExpression) != nil
        if (aboutPDF || (pinned && !elsewhere))
            && command.range(
                of:
                    #"^(?:tell me|what|which|who|how|when|where|why|explain|summari[sz]e|describe|give me)\b"#,
                options: .regularExpression) != nil
        {
            guard
                command.range(
                    of:
                        #"\b(?:pages? (?:\d+|one|two|three|four|five|six|seven|eight|nine|ten)|(?:another|next|previous|last|first|other) pages?)\b"#,
                    options: .regularExpression) == nil
            else {
                throw UserIssue("Go to that page first, then ask about it.")
            }
            return .question(original, coverage: coverage)
        }
        if direct
            || (pinned && !elsewhere
                && command.range(of: #"^(?:scroll|page|go to page)\b"#, options: .regularExpression)
                    != nil)
        {
            throw UserIssue("Use one PDF instruction, such as “next page” or “go to page 3”.")
        }
        return nil
    }
}
