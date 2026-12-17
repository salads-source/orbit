import Foundation
import OrbitCore

struct LiveSite: Codable, Equatable, Sendable, Identifiable {
    let title: String
    let url: String
    var id: String { url }

    /// Returned titles alone are not an identity check. Automatically open
    /// only when the whole title also appears in a host label or path segment.
    /// The browser is always an empty, untrusted workspace.
    func matches(_ name: String) -> Bool {
        func key(_ value: String) -> String {
            value.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
        let expected = key(name)
        guard expected.count >= 3, name.utf8.allSatisfy({ $0 < 128 }),
            title.utf8.allSatisfy({ $0 < 128 }), key(title) == expected,
            let address = URLComponents(string: url), address.scheme == "https",
            let host = address.host, address.user == nil, address.password == nil,
            address.query == nil, address.fragment == nil, address.port == nil
        else { return false }
        let groups = host.split(separator: ".").dropLast() + address.path.split(separator: "/")
        return groups.contains { key(String($0)) == expected }
    }
}

/// Small local grammar for *destinations*. The body of a task is still
/// planned from the user's words and the actual contents of each workspace.
struct LiveRequest: Equatable {
    let name: String
    let address: String?
    let instruction: String?
    let directions: Bool
    let needsLookupReview: Bool
    private(set) var missingApp = false
    private static let options: String.CompareOptions = [.regularExpression, .caseInsensitive]

    static func normalized(_ input: String) -> String {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.unicodeScalars.count <= 4096 else { return text }
        let brand = NSRegularExpression.escapedPattern(for: Brand.name)
        let prefix =
            #"^(?:(?:ok(?:ay)?|hey|hi|hello|please|"# + brand
            + #")[,!.\s]+){0,4}(?:(?:(?:can|could|would|will)\s+(?:you|we)|let['’]s|i['’]d like you to)\s+)?(?:please[,\s]+)?(?:just\s+)?"#
        return text.replacingOccurrences(of: prefix, with: "", options: options)
            .replacingOccurrences(of: #"^(?:pull up|bring up)\s+"#, with: "Open ", options: options)
    }

    static func explicitScreen(_ text: String) -> Bool {
        // Only a destination outside a quoted label or value can release
        // the current window pin. Keep the original instruction intact.
        guard text.unicodeScalars.count <= 4096,
            let quotes = try? OrderedCommand.quotedRanges(in: text)
        else { return false }
        var outside = ""
        var start = text.startIndex
        for quote in quotes {
            outside += text[start..<quote.lowerBound]
            outside += "…"
            start = quote.upperBound
        }
        outside += text[start...]
        guard
            let screen = outside.range(
                of:
                    #"\b(?:(?:my|this|current|front|active|foreground) (?:screen|window|desktop|app)|in front of me)\b"#,
                options: options)
        else { return false }
        // Dictation can omit quotes. A user can still explicitly name the
        // target before the entry command, e.g. “In this window, type …”.
        return outside[..<screen.lowerBound].range(
            of:
                #"\b(?:type|enter|paste|copy|write|insert|replace|fill|dictate|set|rename|search for|look for|look up|called|named|labelled|labeled)\b"#,
            options: options) == nil
    }

    /// An unqualified "open" can mean a site. The caller must already have
    /// proved that there is no installed match. Reuse the same local name
    /// checks as "go to", then require an explicit choice before networking.
    static func alternative(_ text: String, for intent: CommandIntent) -> Self? {
        guard case .application(let name, let instruction) = intent,
            let prefix = text.range(of: #"^open(?: up)?\s+"#, options: options),
            text[prefix.upperBound...].hasPrefix(name),
            !CommandIntent.isMailAlias(name),
            name.range(
                of:
                    #"\b(?:app|application|finder|directory|attachment|drive|local|private|inbox|draft)\b"#,
                options: options) == nil,
            let candidate = try? site("Go to " + name),
            candidate.name == name, candidate.address == nil, candidate.instruction == nil,
            candidate.needsLookupReview, !candidate.directions
        else { return nil }
        // The app parser treats any "and" as a separator. Don't offer a
        // search for the first half of a possibly longer missing app name.
        let suffix = text[prefix.upperBound...].dropFirst(name.count)
        if suffix.range(of: #"^\s+and\s+(?!then\b)"#, options: options) != nil,
            !startsInstruction(instruction ?? "")
        {
            return nil
        }
        var result = Self(
            name: name, address: nil, instruction: instruction, directions: false,
            needsLookupReview: true)
        result.missingApp = true
        return result
    }

    private static func startsInstruction(_ text: String) -> Bool {
        CommandIntent.isVoiceCommand(text)
            || text.range(
                of:
                    #"^(?:please|just|help me|who|what|when|where|why|how|which|can|could|would|is|does|ask|answer|give|tell|report|copy|write|save|send|download|upload|remove|delete)\b"#,
                options: options) != nil
    }

    /// A bare "and" can belong to the title. Keep scanning until a real
    /// instruction starts and review the complete ambiguous name locally.
    /// Quoting the title makes verb-like words inside it unambiguous.
    private static func titleParts(_ text: String, playVerb: Bool, literal: Bool)
        -> (name: String, instruction: String?, review: Bool)?
    {
        var start = text.startIndex
        let quote: Character? =
            switch text.first {
            case "\"": "\""
            case "“": "”"
            default: nil
            }
        if let quote {
            guard let end = text.dropFirst().firstIndex(of: quote) else { return nil }
            start = text.index(after: end)
        }
        var review = false
        var name = text
        var instruction: String?
        while let join = text.range(
            of: #"(?:,\s*(?:(?:and then|and|then)\s+)?|\s+(?:and then|then|and)\s+)"#,
            options: options, range: start..<text.endIndex)
        {
            let tail = String(text[join.upperBound...])
            let head = String(text[..<join.lowerBound])
            if quote == nil, text[join].trimmingCharacters(in: .whitespaces).lowercased() == "and",
                head.utf8.count <= 70, !head.contains("."),
                !startsInstruction(tail)
            {
                review = true
                start = join.upperBound
                continue
            }
            name = head
            instruction = tail
            break
        }
        if !literal || quote != nil {
            name = name.replacingOccurrences(
                of: playVerb
                    ? #"(?: (?:online|for me|in real[ -]?time|live|automatically)){1,3}$"#
                    : #" (?:for me|automatically)$"#,
                with: "", options: options)
        }
        if let quote {
            guard name.last == quote else { return nil }
            name = String(name.dropFirst().dropLast())
        }
        return (name, instruction, review)
    }

    static func site(_ text: String) throws -> Self? {
        guard text.unicodeScalars.count <= 4096 else { return nil }
        let body = text.trimmingCharacters(in: CharacterSet(charactersIn: " .!?"))
        guard
            let first = body.range(
                of:
                    #"^(?:open(?: up)?|visit|go to|take me to|navigate to|browse to|(?:help me )?play)\s+"#,
                options: options)
        else { return nil }
        let playVerb = body[first].lowercased().contains("play")
        var destination = String(body[first.upperBound...])
        let named = destination.range(
            of: #"^(?:the )?(?:web ?site|site|online game|game)(?: for| called| named)?\s+"#,
            options: options)
        let literal =
            named.map {
                destination[$0].range(of: #"\b(?:called|named)\b"#, options: options) != nil
            } ?? false
        if let named { destination = String(destination[named.upperBound...]) }
        guard let title = titleParts(destination, playVerb: playVerb, literal: literal)
        else { return nil }
        destination = title.name
        let instruction = title.instruction
        let playClause =
            instruction?.range(
                of:
                    #"^(?:(?:please|just)\s+)?(?:help me\s+)?play(?: it| this(?: game)?| the game)?(?: (?:for me|in real[ -]?time|live|automatically|by yourself)){0,2}$"#,
                options: options) != nil
        let play = playVerb || playClause
        guard play || named != nil || !body[first].lowercased().hasPrefix("open") else { return nil }
        if !destination.contains("://"), CommandIntent.containsFileReference(destination) {
            throw UserIssue(
                "For a website, give the full HTTPS address. For a local file, name its format.")
        }
        if playVerb && instruction != nil && !playClause { return nil }
        if play
            && destination.range(
                of:
                    #"\b(?:songs?|tracks?|music|albums?|playlist|radio|podcast|video|movies?|artist|by|on|from|with|match|pvp|versus|against|ranked|me|it|this|my|that)\b"#,
                options: options) != nil
        {
            return nil
        }
        if case .website(let url, nil) = try? CommandIntent.parse("Open " + destination) {
            guard play || named != nil else { return nil }
            // A Live shorthand must not carry another destination's instruction
            // into this site's goal. The ordinary path validates the full list,
            // then resolves each destination under a separate grant.
            if let sequence = try OrderedCommand.parse(text) {
                guard case .website(let firstURL, _) = sequence.steps.first?.destination,
                    firstURL == url, !play
                else { throw multipleSites }
                return nil
            }
            if try OrderedCommand.requiresToolReview(text) { return nil }
            return LiveRequest(
                name: destination, address: url,
                instruction: play ? nil : instruction, directions: play, needsLookupReview: false)
        }
        if destination.range(
            of: #"^(?:this|that|the|my|our|next|first|previous|last|and)\b|\band$"#, options: options)
            != nil
        {
            return nil
        }
        guard
            destination.range(
                of: #"^[A-Za-z0-9]{1,22}(?:[ '-][A-Za-z0-9]{1,22}){0,6}$"#,
                options: .regularExpression) != nil,
            (2...70).contains(destination.utf8.count),
            destination.range(
                of:
                    #"\b(?:documents?|files?|folders?|notes?|desktops?|pdf|music|mail|send|delete|click|type|passwords?|login|accounts?|sign in|work|office|download|private|personal|secrets?|inbox|credentials?|tokens?|my|me|approve|submit|install|open|upload)\b"#,
                options: options) == nil
        else { return nil }
        // Never search a public name from a multi-destination command. Keep
        // quoted words such as “then open” inside the user's text.
        if try OrderedCommand.parse(text) != nil || OrderedCommand.requiresToolReview(text) {
            throw multipleSites
        }
        // "Go to <name>" may refer to a project in the current app. "Play
        // <name>" could be a recording. Resolve those locally with the user
        // before treating the name as a public search.
        return LiveRequest(
            name: destination, address: nil,
            instruction: play ? nil : instruction, directions: play,
            needsLookupReview: title.review || (named == nil && !playClause))
    }

    private static let multipleSites = UserIssue(
        "Use an exact website address for each site or give one destination at a time.")
}
