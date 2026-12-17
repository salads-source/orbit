import Foundation

/// A narrow, complete source list in a final user request. No inference,
/// source contents or ambient app context participate in this decision.
struct MixedSourceQuestion {
    let steps: [GoalStep]
    let filter: LocalFileQuery

    init?(_ request: String) {
        guard request.unicodeScalars.count <= 4096, request.contains("."),
            TaskOutline.mentionsFile(request),
            !TaskOutline.requestsDraft(request),
            !request.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) && !$0.properties.isWhitespace
            })
        else { return nil }
        let text = CommandIntent.requestBody(
            request.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        guard let list = Self.sources(in: text) else { return nil }
        // Separate only whole clauses. A word or comma inside a URL path
        // cannot introduce a destination.
        let clauses = list.replacingOccurrences(
            of: #"(?i), (?:and )?| (?:and|with|versus|vs|&) "#, with: "\n", options: .regularExpression
        ).components(separatedBy: "\n")
        guard (2...5).contains(clauses.count) else { return nil }
        var steps: [GoalStep] = []
        var file: LocalFileQuery?
        var sites = Set<String>()
        for clause in clauses {
            if let last = clause.split(separator: " ").last, let address = TaskOutline.site(last) {
                let label = String(clause[..<last.startIndex].dropLast())
                // A bare origin and its slash spelling load the same root.
                let key = URLComponents(string: address)?.path == "" ? address + "/" : address
                guard !last.contains(where: { "\"'‘’“”".contains($0) }),
                    label.isEmpty || Self.siteLabel(label),
                    sites.insert(key).inserted
                else { return nil }
                steps.append(.init(tool: .website, target: address, instruction: TaskOutline.sourceRead))
            } else {
                guard file == nil, let query = Self.localFile(clause) else { return nil }
                file = query
                steps.append(.init(tool: .files, target: query.words))
            }
        }
        guard let file, !sites.isEmpty, sites.count == TaskOutline.userSites(request).count else {
            return nil
        }
        self.filter = file
        self.steps = steps + [GoalStep(tool: .answer)]
    }

    private static func sources(in text: String) -> String? {
        let comparison = #"(?i)^(?:compare|contrast|summari[sz]e|synthesi[sz]e) "#
        let lookup =
            #"(?i)^(?:read|review|check|inspect|consult|find|locate|use|using|look at|look up) "#
        let ending =
            #"(?i)(?:, | (?:and|then|to) )(?:(?:and|then) )?(?=(?:tell me|answer|explain|compare|contrast|summari[sz]e|synthesi[sz]e|which|what|when|where|why|how|who)\b)"#
        if let lead = text.range(of: comparison, options: .regularExpression)
            ?? text.range(of: lookup, options: .regularExpression)
        {
            let remainder = String(text[lead.upperBound...])
            // An explicit comparison can join the references instead of
            // leading them. Both sides still have to parse as whole sources.
            if let link = remainder.range(
                of: #"(?i)(?:, | )(?:and |then )(?:compare|contrast) it (?:with|against|to) "#,
                options: .regularExpression)
            {
                return remainder.replacingCharacters(in: link, with: " and ")
            }
            if let boundary = remainder.range(of: ending, options: .regularExpression) {
                let question = String(remainder[boundary.upperBound...]).replacingOccurrences(
                    of: #"(?i)^tell me (?=when )"#, with: "", options: .regularExpression)
                guard singleQuestion(question) else { return nil }
                return String(remainder[..<boundary.lowerBound])
            }
            return text.range(of: comparison, options: .regularExpression) != nil ? remainder : nil
        }
        // A question can also precede a list of explicit references.
        guard
            let split = text.range(
                of: #"(?i) (?:according to|using|based on|given) "#, options: .regularExpression),
            singleQuestion(String(text[..<split.lowerBound]))
        else { return nil }
        return String(text[split.upperBound...])
    }

    private static func singleQuestion(_ text: String) -> Bool {
        // The interpretation clause may not add another source or operation.
        let more =
            #"(?i)[,&]|\b(?:and|also|with|plus|then|consult|refer|using|based on|according to|read|against|check|include|visit|as long as)\b|\b(?:from|in|at|on)\s+(?:my|the|another|this)\b"#
        return safeRead(text) && text.range(of: more, options: .regularExpression) == nil
    }

    private static func safeRead(_ text: String) -> Bool {
        let other =
            #"(?i)\b(?:provided|assuming|depending|instead|afterwards|except|or|but|email|reply|forward|message|notify|purchase|pay|attach|transfer|replace|rename|move|cancel|desktop|browser|screen|attachment)\b"#
        return TaskOutline.directRead(text) && text.range(of: other, options: .regularExpression) == nil
    }

    private static func siteLabel(_ text: String) -> Bool {
        guard
            text.range(
                of: #"(?i)^(?:[\p{L}\p{M}\p{N}-]+ ){0,8}(?:at|on|from)$"#, options: .regularExpression)
                != nil,
            text.range(
                of: #"(?i)\b(?:this|another|current|active|selected|local|in|to)\b"#,
                options: .regularExpression) == nil
        else { return false }
        return safeRead("Read " + text)
    }

    private static func localFile(_ clause: String) -> LocalFileQuery? {
        var subject = clause
        if let last = subject.last, ".?!".contains(last) { subject.removeLast() }
        let location = subject.range(
            of:
                #"(?i) (?:on|in|from) (?:(?:my|this|the) )?(?:mac|computer|downloads|desktop|documents)(?: folder)?$"#,
            options: .regularExpression)
        if let location { subject.removeSubrange(location) }
        let local = subject.range(
            of: #"(?i)^(?:my |(?:the )?(?:local|selected|chosen) )"#, options: .regularExpression)
        subject = subject.replacingOccurrences(
            of: #"(?i)^((?:(?:my|the|a) )?)(?:selected|chosen|local) "#, with: "$1",
            options: .regularExpression)
        let type = subject.range(of: #"(?i) (?:file|document)$"#, options: .regularExpression)
        var words = type.map { String(subject[..<$0.lowerBound]) } ?? subject
        let filename = words.range(
            of: #"(?i)\.(?:txt|md|markdown|csv|tsv)$"#, options: .regularExpression)
        if let filename { words.removeSubrange(filename) }
        guard filename != nil || (type != nil && (location != nil || local != nil)),
            words.range(
                of: #"(?i)\b(?:this|that|current|active|open|in|on|at|from|to|using|for|and)\b"#,
                options: .regularExpression) == nil,
            safeRead("Read " + words.replacingOccurrences(of: "_", with: " ")),
            let filter = try? LocalFileQuery.parse("Find " + subject),
            !filter.words.isEmpty,
            Set(filter.extensions).isSubset(of: ["txt", "text", "md", "markdown", "csv", "tsv"])
        else { return nil }
        return filter
    }
}
