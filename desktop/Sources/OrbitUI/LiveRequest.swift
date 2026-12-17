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
        text.range(
            of:
                #"\b(?:(?:my|this|current|front|active|foreground) (?:screen|window|desktop|app)|in front of me)\b"#,
            options: options) != nil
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
        var result = Self(
            name: name, address: nil, instruction: instruction, directions: false,
            needsLookupReview: true)
        result.missingApp = true
        return result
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
        var instruction: String?
        if let join = destination.range(
            of: #"(?:,\s*(?:(?:and|then)\s+)?|\s+(?:and then|then|and)\s+)"#, options: options)
        {
            instruction = String(destination[join.upperBound...])
            destination = String(destination[..<join.lowerBound])
        }
        let playClause =
            instruction?.range(
                of:
                    #"^(?:(?:please|just)\s+)?(?:help me\s+)?play(?: it| this(?: game)?| the game)?(?: (?:for me|in real[ -]?time|live|automatically|by yourself)){0,2}$"#,
                options: options) != nil
        let play = playVerb || playClause
        let named = destination.range(
            of: #"^(?:the )?(?:web ?site|site|online game|game)(?: for| called| named)?\s+"#,
            options: options)
        guard play || named != nil || !body[first].lowercased().hasPrefix("open") else { return nil }
        if let named { destination = String(destination[named.upperBound...]) }
        destination = destination.replacingOccurrences(
            of: #"(?: (?:online|for me|in real[ -]?time|live|automatically)){1,3}$"#,
            with: "", options: options)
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
        if case .website(let url, _) = try? CommandIntent.parse("Open " + destination) {
            guard play || named != nil else { return nil }
            return LiveRequest(
                name: destination, address: url,
                instruction: play ? nil : instruction, directions: play, needsLookupReview: false)
        }
        if destination.range(
            of: #"^(?:this|that|the|my|our|next|first|previous|last)\b"#, options: options) != nil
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
                    #"\b(?:documents?|files?|folders?|notes?|desktops?|pdf|music|mail|send|delete|click|type|password|login|account|sign in|work|office|download)\b"#,
                options: options) == nil
        else { return nil }
        // "Go to <name>" may refer to a project in the current app. "Play
        // <name>" could be a recording. Resolve those locally with the user
        // before treating the name as a public search.
        return LiveRequest(
            name: destination, address: nil,
            instruction: play ? nil : instruction, directions: play,
            needsLookupReview: named == nil && !playClause)
    }
}
