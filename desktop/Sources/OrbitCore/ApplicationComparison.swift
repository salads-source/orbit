import Foundation

extension CommandIntent {
    /// These are candidate names, never destinations. "Compare totals in
    /// March and in April" must remain a question about the current view
    /// unless the application catalogue supplies independent evidence.
    package static func comparisonCandidates(_ text: String) -> [String]? {
        guard text.unicodeScalars.count <= 4096 else { return nil }
        let request = requestBody(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let options: String.CompareOptions = [.regularExpression, .caseInsensitive]
        guard
            let lead = request.range(
                of: #"^(?:compare|contrast|(?:what (?:are|is) (?:the )?)?differences? between)\s+"#,
                options: options),
            request.range(
                of:
                    #"\b(?:this|these|here|current|selected|visible|then|afterwards|instead|files?|documents?|folders?|dot)\b|[“”"@/\\:]"#,
                options: options) == nil,
            TaskOutline.userSites(request).isEmpty, !TaskOutline.requestsDraft(request)
        else { return nil }
        let body = String(request[lead.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ".!?")))
        let chunks = body.replacingOccurrences(
            of: #"\s*,\s*(?:and\s+)?|\s+(?:and|with|vs\.?|versus|to)\s+"#, with: "\n",
            options: options
        ).components(separatedBy: "\n")
        guard (2...5).contains(chunks.count) else { return nil }
        let names = chunks.map { chunk -> String in
            let name = chunk.replacingOccurrences(
                of: #"^(?:.*\s+)?(?:in|from|on|between)\s+"#, with: "", options: options)
            return name.replacingOccurrences(
                of: #"^(?:the\s+)?(?:app|application)\s+"#, with: "", options: options
            )
            .trimmingCharacters(in: .whitespaces)
        }
        guard names.allSatisfy({ (try? applicationName($0)) == $0 }) else { return nil }
        return names
    }
}
