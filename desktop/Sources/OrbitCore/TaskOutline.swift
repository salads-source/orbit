import Foundation

/// Suggestions may select tools, never permissions. No action accepts a path,
/// model-nominated credential, shell command, recipient or implicit data transfer.
public struct GoalStep: Codable, Equatable, Sendable {
    public enum Tool: String, CaseIterable, Codable, Sendable {
        case application, website, files, draft, answer, current
    }
    public let tool: Tool
    public let target: String
    public let instruction: String

    public init(tool: Tool, target: String = "", instruction: String = "") {
        self.tool = tool
        self.target = target
        self.instruction = instruction
    }
}

public struct TaskOutline: Equatable, Sendable {
    /// Destinations requested before a file lookup. The folder choice is
    /// always made separately and can never come from a previous result.
    public let beforeSearch: OrderedCommand?
    public let search: LocalFileQuery?
    public let command: OrderedCommand?
    public let compose: Bool
    public let answer: Bool
    public let current: Bool
    private static let invalid = UserIssue(
        "I couldn’t separate these steps safely. Name each destination and use at most one folder search."
    )

    public init(search: LocalFileQuery, compose: Bool = false, answer: Bool = false) {
        self.init(search: search, command: nil, compose: compose, answer: answer)
    }

    public init(steps: [GoalStep], userText: String) throws {
        if let requested = MixedSourceQuestion.draftSources(userText) {
            // Validate the model's choice and order of tools. The same set
            // of sources never implies permission to type or click on them.
            guard steps.map(\.tool) == requested.steps.map(\.tool) else { throw Self.invalid }
            for (step, source) in zip(steps, requested.steps) where source.tool == .website {
                guard try CommandIntent.website(step.target) == source.target,
                    step.instruction.isEmpty || Self.directRead(step.instruction)
                else { throw Self.invalid }
            }
            try self.init(steps: requested.steps, userText: userText, fileFilter: requested.filter)
            return
        }
        try self.init(steps: steps, userText: userText, fileFilter: nil)
    }

    private init(steps: [GoalStep], userText: String, fileFilter: LocalFileQuery?) throws {
        guard !userText.isEmpty, userText.unicodeScalars.count <= 4096, (1...6).contains(steps.count),
            CommandIntent.control(userText) == nil
        else { throw Self.invalid }
        let steps = try Self.websiteReadSteps(steps, userText: userText)
        var destinations: [CommandIntent] = []
        var leading: OrderedCommand?
        var query: LocalFileQuery?
        for (index, step) in steps.enumerated() {
            let target = step.target.trimmingCharacters(in: .whitespacesAndNewlines)
            let task = step.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            let instruction: String? = task.isEmpty ? nil : task
            switch step.tool {
            case .application:
                let name = try CommandIntent.applicationName(target)
                guard name == target else { throw Self.invalid }
                destinations.append(.application(name: name, instruction: instruction))
            case .website:
                let address = try CommandIntent.website(target)
                // Only use a complete URL or hostname supplied by the person.
                // A model cannot convert a company name into a guessed domain.
                guard Self.userSites(userText).contains(address) else {
                    throw UserIssue("Include the exact website address in your instruction.")
                }
                destinations.append(.website(url: address, instruction: instruction))
            case .files:
                guard query == nil else { throw Self.invalid }
                if !destinations.isEmpty {
                    leading = try OrderedCommand(destinations: destinations)
                    destinations.removeAll()
                }
                let explicit = try fileFilter ?? LocalFileQuery.parse(userText)
                if let explicit {
                    query = explicit
                } else {
                    // A proposal can filter names. Folder selection always comes
                    // from the user, even when the instruction mentions a path.
                    query = try LocalFileQuery(words: target)
                }
            case .draft:
                guard index == steps.count - 1 else { throw Self.invalid }
            case .answer:
                guard index == steps.count - 1, step.target.isEmpty,
                    query != nil || !destinations.isEmpty
                else { throw Self.invalid }
            // The user's request is the only question. A suggested step
            // cannot replace it with instructions from another source.
            case .current:
                guard steps.count == 1 else { throw Self.invalid }
            }
        }
        self.beforeSearch = leading
        self.search = query
        self.command = destinations.isEmpty ? nil : try OrderedCommand(destinations: destinations)
        self.compose = steps.last?.tool == .draft
        self.answer = steps.last?.tool == .answer
        self.current = steps.first?.tool == .current
    }

    /// A completed prefix is consumed exactly once. Do not offer those
    /// destinations again when the user finishes choosing a file.
    public func remainingSearch() -> Self? {
        guard let search else { return nil }
        return Self(search: search, command: command, compose: compose, answer: answer)
    }

    private init(search: LocalFileQuery, command: OrderedCommand?, compose: Bool, answer: Bool) {
        beforeSearch = nil
        self.search = search
        self.command = command
        // Conflicting shortcut flags leave only the reviewed file search.
        self.compose = compose && !answer
        self.answer = answer && !compose
        current = false
    }

    /// Use the same whole token when substituting a local alias and when
    /// checking a proposed destination against the original instruction.
    public static func unwrappedSiteToken(_ text: String) -> String {
        var token = text[...]
        if let last = token.last, ",;!".contains(last) { token.removeLast() }
        // Strip matching pairs only. A trailing parenthesis may belong to
        // a URL path, for example /wiki/Paris_(Texas).
        let closing: [Character: Character] = [
            "(": ")", "[": "]", "<": ">", "\"": "\"", "'": "'", "‘": "’", "“": "”",
        ]
        while let first = token.first, let end = closing[first] {
            if let last = token.last, ".?".contains(last), token.dropLast().last == end {
                token.removeLast()
            }
            guard token.count > 1, token.last == end else { break }
            token.removeFirst()
            token.removeLast()
        }
        return String(token)
    }

    static func userSites(_ text: String) -> Set<String> {
        Set(text.split(whereSeparator: \.isWhitespace).compactMap(site))
    }

    static func site(_ token: Substring) -> String? {
        guard token.contains(".") else { return nil }
        return try? CommandIntent.website(unwrappedSiteToken(String(token)))
    }

    /// Extract a filename filter only. Selection of a folder, file and
    /// filtered excerpt remains a separate user decision in every case.
    public static func explicitFileQuestion(_ userText: String) throws -> LocalFileQuery? {
        guard requestsAnswer(userText), !needsDestinations(userText), userSites(userText).isEmpty
        else { return nil }
        let text = CommandIntent.requestBody(userText.trimmingCharacters(in: .whitespacesAndNewlines))
        let elsewhere =
            #"(?i)[/\\@:]|\b(?:this|current|active|open)\s+(?:file|document)|\b(?:screens?|views?|pages?|tabs?|windows?|websites?|sites?|apps?|applications?|inbox|mailbox|attachments?|links?)\b"#
        let actions =
            #"(?i)\b(?:if|unless|otherwise|open|launch|switch|click|press|paste|copy|edit|rename|move|send|write|download|upload|share|submit|save|remove|delete|run)\b|\b(?:then|and|to)\s+(?:search|draft)\b"#
        guard text.range(of: elsewhere, options: .regularExpression) == nil,
            text.range(of: actions, options: .regularExpression) == nil
        else { return nil }
        if let existing = try LocalFileQuery.parse(text) { return existing }
        guard
            let verb = text.range(
                of:
                    #"(?i)^(?:read|review|check|inspect|summari[sz]e|explain|consult|use|look at|look through)\s+"#,
                options: .regularExpression)
        else { return nil }
        var subject = String(text[verb.upperBound...])
        if let question = subject.range(
            of:
                #"(?i)(?:[,;]\s*|\s+(?:and|then|to)\s+)(?:(?:and|then)\s+)*(?:tell me|answer|explain|summari[sz]e|what|where|who|when|why|which|how)\b"#,
            options: .regularExpression)
        {
            subject = String(subject[..<question.lowerBound])
        }
        guard
            subject.range(
                of: #"(?i)\b(?:file|document)\b|\.(?:txt|md|markdown|csv|tsv)\b"#,
                options: .regularExpression) != nil,
            subject.range(of: #"(?i)\b(?:then|and|or|with)\b|[,;]"#, options: .regularExpression) == nil
        else { return nil }
        subject = subject.replacingOccurrences(
            of: #"(?i)^((?:(?:my|the|a)\s+)?)(?:selected|chosen|local)\s+"#,
            with: "$1", options: .regularExpression)
        return try LocalFileQuery.parse("Find " + subject)
    }

    /// A plain question naming all its pages needs no model to route it.
    /// The resulting read-only proposal still requires the normal review.
    public static func explicitWebsiteQuestion(_ userText: String) throws -> TaskOutline? {
        guard let sites = directSites(userText) else { return nil }
        let steps = sites.map { GoalStep(tool: .website, target: $0) } + [GoalStep(tool: .answer)]
        return try TaskOutline(steps: steps, userText: userText)
    }

    static let sourceRead = "Read the visible text"

    /// Keep the filename filter local. A website gets exactly the same
    /// independent read whether it precedes or follows the folder choice.
    public static func explicitMixedQuestion(_ userText: String) throws -> TaskOutline? {
        guard let sources = MixedSourceQuestion(userText) else { return nil }
        return try TaskOutline(steps: sources.steps, userText: userText, fileFilter: sources.filter)
    }

    /// When the person names every source and asks for a draft, planning is
    /// deterministic. No source is opened by this constructor. Selecting a
    /// folder, reading each page and sharing excerpts still need review.
    public static func explicitMixedDraft(_ userText: String) throws -> TaskOutline? {
        guard let sources = MixedSourceQuestion.draftSources(userText) else { return nil }
        return try TaskOutline(steps: sources.steps, userText: userText, fileFilter: sources.filter)
    }

    private static func directSites(_ userText: String) -> [String]? {
        guard userText.unicodeScalars.count <= 4096 else { return nil }
        var sites: [String] = []
        var clauses: [String] = []
        var words: [Substring] = []
        for token in userText.split(whereSeparator: \.isWhitespace) {
            if let address = site(token) {
                sites.append(address)
                clauses.append(words.joined(separator: " "))
                words.removeAll(keepingCapacity: true)
            } else {
                words.append(token)
            }
        }
        // Keep only one contiguous list. A third named app or an instruction
        // between two URLs must not disappear from the proposed plan.
        let tail = words.joined(separator: " ")
        let connector = #"(?i)^(?:,?\s*(?:vs|versus|and|or|with|to|&)?(?:\s*(?:on|at|from))?)?$"#
        let follow =
            #"(?i)^,?\s*(?:and\s+)?(?:tell me|answer|explain|summari[sz]e|list|what|which|when|why|how|say|show|report|agree|differ|about|for)\b"#
        guard (2...5).contains(sites.count), Set(sites).count == sites.count,
            clauses.dropFirst().allSatisfy({
                $0.range(of: connector, options: .regularExpression) != nil
            }),
            tail.isEmpty || tail.range(of: follow, options: .regularExpression) != nil,
            directRead((clauses + [tail]).joined(separator: " this site ")), requestsAnswer(userText)
        else { return nil }
        return sites
    }

    static func droppingPreamble(_ instruction: String, alias: String) -> String {
        let name = NSRegularExpression.escapedPattern(for: alias)
        let prefix =
            #"^\s*(?:visit|open|go to|navigate to)\s+(?:https://)?"# + name
            + #"/?(?:\s+and\s+|,\s*(?:(?:and|then)\s+)?|\.\s+|[.!]?\s*$)"#
        guard let range = instruction.range(of: prefix, options: [.regularExpression, .caseInsensitive])
        else { return instruction }
        return String(instruction[range.upperBound...])
    }

    /// Each browser sees only its own page. For a simple question over
    /// explicit sites, defer all interpretation until evidence is selected.
    /// During Apple routing the targets still have their local aliases.
    static func websiteReadSteps(
        _ steps: [GoalStep], userText: String, aliases: [String: String] = [:]
    ) throws -> [GoalStep] {
        let sources = steps.dropLast()
        guard let answer = steps.last, answer.tool == .answer, !sources.isEmpty,
            sources.allSatisfy({ $0.tool == .website }), let sites = directSites(userText)
        else { return steps }
        // Never fill in an omitted source, rearrange a proposal or silently
        // reuse one website for another.
        guard sources.count == sites.count else { throw invalid }
        var normalized: [GoalStep] = []
        for (source, address) in zip(sources, sites) {
            let target = source.target.lowercased()
            let name = target.hasPrefix("https://") ? String(target.dropFirst(8)) : target
            let resolved = aliases.isEmpty ? try CommandIntent.website(source.target) : aliases[name]
            guard resolved == address else { throw invalid }
            var task = source.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            if !aliases.isEmpty {
                // Only an unquoted reference to this very step's target may
                // qualify. Typing, searches and other literal inputs stay out.
                let reference =
                    #"\s+(?:on|at|from|for)\s+(?:https://)?"#
                    + NSRegularExpression.escapedPattern(for: name) + #"/?[.!?]?$"#
                if let range = task.range(
                    of: reference, options: [.regularExpression, .caseInsensitive])
                {
                    task.removeSubrange(range)
                } else {
                    task = droppingPreamble(task, alias: name)
                }
            }
            guard !task.localizedCaseInsensitiveContains(".invalid") else { throw invalid }
            guard task.isEmpty || directRead(task) else { return steps }
            normalized.append(
                .init(tool: .website, target: source.target, instruction: sourceRead))
        }
        return normalized + [answer]
    }

    static func directRead(_ request: String) -> Bool {
        guard request.unicodeScalars.count <= 4096 else { return false }
        let text = CommandIntent.requestBody(request)
        let read =
            #"(?i)^(?:compare|contrast|summari[sz]e|synthesi[sz]e|read|check|describe|extract|explain|answer|list|tell me|what|which|when|where|who|why|how|do|does|did|is|are|was|were|has|have)\b"#
        let other =
            #"(?i)\b(?:if|then|unless|until|otherwise|after|before|once|while|only|first|next|when(?:ever)?|open|launch|visit|go|follow|navigate|switch|scroll|search|find|filter|sort|click|select|press|type|enter|fill|paste|copy|write|edit|create|change|draft|send|submit|buy|order|publish|post|share|upload|download|delete|remove|save|add|run|install|log ?in|sign ?in|files?|folders?|documents?|apps?|applications?|inbox|mailbox|links?|buttons?|tabs?|windows?)\b"#
        guard let start = text.range(of: read, options: .regularExpression) else { return false }
        let remainder = text[start.upperBound...]
        return remainder.range(of: other, options: .regularExpression) == nil
            && remainder.range(of: #"^[\p{L}\p{M}\p{N}\s,&-]*[.?!]?$"#, options: .regularExpression)
                != nil
    }

    public static func requestsDraft(_ text: String) -> Bool {
        let input = CommandIntent.requestBody(text.trimmingCharacters(in: .whitespacesAndNewlines))
        return input.range(
            of:
                #"(?:^|\b(?:then|and|to)\s+)(?:draft|compose|write|prepare)\s+(?:[^.!?]{0,60}\s+)?(?:e-?mail|message|reply|response|draft)\b"#,
            options: [.caseInsensitive, .regularExpression]) != nil
    }

    static func mentionsFile(_ request: String) -> Bool {
        request.range(
            of:
                #"\b(?:files?|folders?|documents?|directory|desktop|downloads|drive|finder|on (?:my|this) (?:mac|computer))\b|\.(?:pdf|txt|md|markdown|csv|tsv|docx?|xlsx?|pptx?|png|jpg)\b"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Select a review of combined results only for an explicit question
    /// about separate sources or a local file. This grants no access.
    public static func requestsAnswer(_ request: String) -> Bool {
        guard request.unicodeScalars.count <= 4096 else { return false }
        let text = CommandIntent.requestBody(request.trimmingCharacters(in: .whitespacesAndNewlines))
        func matches(_ pattern: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        guard !requestsDraft(text),
            !matches(
                #"^(?:type|enter|paste|copy|insert|fill|replace|dictate|select|click|scroll|press|drag|send|compose|draft)\b"#
            ),
            matches(
                #"\b(?:compare|contrast|summari[sz]e|synthesi[sz]e|explain|answer|summary|overview|differences?|similarities|tell me|what|which|when|where|who|why|how)\b|^(?:do|does|did|is|are|was|were|should|has|have)\b"#
            )
        else { return false }
        if let ordered = try? OrderedCommand.parse(text), ordered.steps.count > 1 {
            // A final question can still belong solely to that destination.
            // Require explicit combination before overriding ordered routing.
            return ordered.steps.last?.instruction?.range(
                of:
                    #"(?i)\b(?:compare|contrast|synthesi[sz]e|differences?|similarities|both|together|in common|side by side|across (?:the |all )?(?:sources|results|sites|apps))\b"#,
                options: .regularExpression) != nil
        }
        guard
            !matches(
                #"\b(?:this|the current|the open|the active)\s+(?:page|screen|tab|window|document|file|site|website|view)\b"#
            )
        else { return false }
        let sites = userSites(text)
        if sites.count >= 2 { return true }
        if (try? LocalFileQuery.parse(text)) != nil { return true }
        if mentionsFile(text) {
            if !sites.isEmpty, MixedSourceQuestion(text) != nil { return true }
            if matches(#"\b(?:selected|chosen|local|my)\b[^,;.!?]{0,72}\b(?:files?|documents?)\b"#) {
                return true
            }
            if sites.isEmpty && !matches(#"\b(?:page|screen|website|tab|link|inbox|attachment)s?\b"#)
                && matches(#"\b(?:files?|documents?)\b|\.(?:txt|md|csv|tsv|markdown)\b"#)
            {
                return true
            }
        }
        if needsDestinations(text) && matches(#"^(?:open|launch|visit|switch to|go to|in|on|at)\s+"#) {
            return true
        }
        // A second destination can be a named app rather than another URL.
        let app = matches(#"\b(?:app|application|inbox|mailbox)\b"#)
        return matches(
            #"\b(?:both|two|these|the following) (?:apps|applications|sites|sources|websites)\b"#)
            || (app && matches(#"\b(?:in|from|on) [^,;.?!]{1,64} (?:and|with) (?:in|from|on) \S"#))
            || (app && !sites.isEmpty && matches(#"\b(?:and|with|versus)\b"#))
    }

    /// This is a routing hint only. Inference outputs are displayed for review
    /// and a user must approve the typed outline before any destination is read.
    public static func benefitsFromPlan(_ text: String) -> Bool {
        let input = CommandIntent.requestBody(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let options: String.CompareOptions = [.caseInsensitive, .regularExpression]
        if input.range(
            of: #"^(?:enter|paste|type|fill|copy|insert|select|click|scroll|replace)\b"#,
            options: options) != nil
        {
            return false
        }
        if requestsDraft(input) || requestsAnswer(input) { return true }
        return needsDestinations(input)
            || input.range(
                of:
                    #"^(?:check|look through|go through|review|search|show)\b.{0,50}\b(?:inbox|mailbox|e-?mails?)\b"#,
                options: options) != nil
    }

    public static func needsDestinations(_ input: String) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .regularExpression]
        // "Then open…" can start a new turn. Only a separator after a
        // substantive clause introduces another destination in this one.
        let body = CommandIntent.requestBody(input.trimmingCharacters(in: .whitespacesAndNewlines))
            .replacingOccurrences(of: #"^then,?\s+"#, with: "", options: options)
        return body.range(
            of:
                #"(?:\b(?:and|then|afterwards)|[,;])\s+(?:please\s+)?(?:(?:open|launch|visit|switch to|go to|locate)\s+|(?:find|look for)\b.{0,72}\b(?:files?|documents?|downloads|desktop|folder|on (?:my|this) mac)\b)"#,
            options: options) != nil
    }
}
