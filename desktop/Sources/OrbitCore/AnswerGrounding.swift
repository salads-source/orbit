import Foundation

/// Local, non-executable evidence for one answer. Only the already filtered
/// text is available here. Clipping and the source count come from the UI.
package struct AnswerGrounding: Sendable {
    let question: String
    let evidence: String
    let partial: Bool
    let focused: Bool
    private let required: [String]
    private let excluded: Set<String>
    private let ambiguous: Bool

    package init(request: String, evidence: String, clipping: [Bool]) throws {
        let parts = try Self.split(evidence, count: clipping.count)
        let receipts = zip(parts, clipping).map { text, truncated in
            truncated ? Self.completePrefix(text) : text
        }
        partial = clipping.contains(true)
        var phrases = receipts
        var selected: Match?
        var conflict = receipts.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var question = request
        if !conflict, receipts.count == 2, let detail = Self.lookupQuestion(request) {
            for index in receipts.indices where !clipping[index] {
                let other = 1 - index
                guard
                    let matches = Self.matches(
                        records: receipts[index], source: receipts[other], question: detail)
                else { continue }
                // Missing and competing records cannot establish a unique
                // answer, even when another candidate looks plausible.
                guard matches.count == 1, let match = matches.first, selected == nil else {
                    conflict = true
                    break
                }
                selected = match
                phrases[index] = match.record
                phrases[other] = match.context
                question = detail
            }
        }
        self.question = conflict ? request : question
        self.evidence = Self.join(conflict ? receipts : phrases)
        self.focused = selected != nil && !conflict
        self.required = selected?.value ?? []
        self.excluded = selected?.alternatives ?? []
        self.ambiguous = conflict
    }

    /// All providers must agree with a uniquely matched record. Never
    /// substitute the value automatically if the proposed answer disagrees.
    package func checked(_ answer: String, supported: Bool = true) throws -> String {
        try LocalPlanner.checkedAnswer(answer, supported: supported && supports(answer))
    }

    func supports(_ answer: String) -> Bool {
        guard !ambiguous else { return false }
        guard focused else { return true }
        let terms = Self.words(answer)
        let uncertain: Set<String> = [
            "not", "neither", "unknown", "unclear", "cannot", "maybe", "insufficient",
            "isn't", "isn’t", "can't", "can’t",
        ]
        return terms.contains(required) && excluded.isDisjoint(with: terms)
            && uncertain.isDisjoint(with: terms)
    }

    private static func split(_ evidence: String, count: Int) throws -> [String] {
        let invalid = UserIssue("The selected sources could not be separated. Review them again.")
        guard (1...6).contains(count) else { throw invalid }
        if count == 1 { return [evidence] }
        // Never let a label inside an untrusted document create another source.
        let headers = try NSRegularExpression(pattern: #"(?m)^\[\d+\]\n"#)
            .matches(in: evidence, range: NSRange(evidence.startIndex..., in: evidence))
            .compactMap { Range($0.range, in: evidence) }
        guard headers.count == count, headers.first?.lowerBound == evidence.startIndex else {
            throw invalid
        }
        return try headers.enumerated().map { index, header in
            guard evidence[header] == "[\(index + 1)]\n" else { throw invalid }
            let end = index + 1 < count ? headers[index + 1].lowerBound : evidence.endIndex
            let part = evidence[header.upperBound..<end]
            if index + 1 == count { return String(part) }
            guard part.hasSuffix("\n\n") else { throw invalid }
            return String(part.dropLast(2))
        }
    }

    private static func join(_ parts: [String]) -> String {
        if parts.count == 1 { return parts[0] }
        return parts.enumerated().map { "[\($0.offset + 1)]\n\($0.element)" }.joined(separator: "\n\n")
    }

    private static func completePrefix(_ text: String) -> String {
        // Browser receipts use middle dots between elements. A clipped number
        // or name in the last element or document line is not usable evidence.
        let body = text.hasSuffix("…") ? String(text.dropLast()) : text
        let ends = [" · ", "\n", ". ", "? ", "! "].compactMap {
            body.range(of: $0, options: .backwards)?.upperBound
        }
        guard let end = ends.max() else { return "" }
        return String(body[..<end]).trimmingCharacters(
            in: .whitespacesAndNewlines.union(.init(charactersIn: "·")))
    }

    private static func lookupQuestion(_ request: String) -> String? {
        guard
            let start = request.range(
                of: #"(?i)\b(?:which|what|where|who|whose)\b"#, options: .regularExpression)
        else { return nil }
        guard
            request.range(
                of:
                    #"(?i)\b(?:both|all|every|each|compare|list|two|several|multiple|differences?|summari[sz]e)\b"#,
                options: .regularExpression) == nil
        else { return nil }
        return String(request[start.lowerBound...])
    }

    private struct Match {
        let record: String
        let context: String
        let value: [String]
        let alternatives: Set<String>
    }

    private static func words(_ text: String) -> [String] {
        // Keep punctuation inside IDs and decimal values. Matching 3.2 as
        // two unrelated digits, or AC-14 as AC 14, can select another row.
        text.matches(of: /[\p{L}\p{M}\p{N}]+(?:[-._'’\/][\p{L}\p{M}\p{N}]+)*/).map {
            $0.output.lowercased()
        }
    }

    private static func lines(_ text: String) -> [String] {
        text.replacingOccurrences(of: " · ", with: "\n")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Detect a repeated two-field relation. A match must link a whole
    /// multiword phrase or an explicit alphanumeric ID to a second receipt.
    /// Substrings, similar names and word frequency alone never choose a row.
    private static func matches(records: String, source: String, question: String) -> [Match]? {
        let rows = lines(records)
        guard (2...32).contains(rows.count), !records.localizedCaseInsensitiveContains("[redacted]"),
            !records.localizedCaseInsensitiveContains(".invalid")
        else { return nil }
        let fields = rows.map(words)
        let common = fields.dropFirst().reduce(Set(fields[0])) { $0.intersection($1) }
        let anchors = Set(words(question)).intersection(common).subtracting([
            "this", "that", "with", "what", "where", "which", "whose", "from", "there", "their",
        ])
        guard anchors.contains(where: { $0.count >= 4 }) else { return nil }
        let template = fields[0].filter(common.contains)
        let variable = fields.map { $0.split(whereSeparator: common.contains).map(Array.init) }
        guard fields.allSatisfy({ $0.filter(common.contains) == template }) else { return nil }
        let context = lines(source).map { (text: $0, tokens: words($0)) }
        // If every row describes the same key and disagrees on the only
        // variable field, there is no defensible choice between its values.
        if variable.allSatisfy({ $0.count == 1 }), Set(variable).count > 1,
            fields[0].split(whereSeparator: { !common.contains($0) }).contains(where: { phrase in
                let key = Array(phrase.prefix(2))
                return validKey(key) && context.contains { $0.tokens.contains(key) }
            })
        {
            return []
        }
        guard
            variable.allSatisfy({
                $0.count == 2 && $0.allSatisfy { (1...5).contains($0.count) }
                    && $0.contains(where: validKey)
            })
        else { return nil }
        var result: [Match] = []
        for (index, pair) in variable.enumerated() {
            for column in pair.indices {
                let key = pair[column]
                guard validKey(key) else { continue }
                let witnesses = context.filter { $0.tokens.contains(key) }
                guard !witnesses.isEmpty else { continue }
                let value = pair[1 - column]
                let alternatives = Set(variable.flatMap { $0[1 - column] }).subtracting(value)
                result.append(
                    Match(
                        record: rows[index], context: witnesses.map(\.text).joined(separator: "\n"),
                        value: value, alternatives: alternatives))
            }
        }
        return result
    }

    private static func validKey(_ parts: [String]) -> Bool {
        parts.count >= 2
            || (parts.count == 1 && parts[0].contains(where: \.isNumber)
                && parts[0].contains(where: \.isLetter))
    }
}
