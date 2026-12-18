import Foundation

/// Only the user's final instruction is eligible for routing. Web page text,
/// transcripts in progress, model output and previous goals never enter here.
public enum CommandIntent: Equatable, Sendable {
    case website(url: String, instruction: String?)
    case application(name: String, instruction: String?)
    case current
    case followup(String)
    case demo

    private static let invalidSite = UserIssue(
        "Name one HTTPS website without a login, query or fragment. No app was read.")
    private static let unclear = UserIssue(
        "Name a website or app, or say what to do in the current window.")

    public static func parse(_ instruction: String) throws -> Self {
        var text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.unicodeScalars.count <= 4096,
            !text.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) && !$0.properties.isWhitespace
            })
        else { throw unclear }
        // Preserve the case and spacing of values that will be typed later.
        text = requestBody(text)
        guard !text.isEmpty else { throw unclear }
        if matches(#"^(?:run|start)(?: the)? offline demo[.!?]?$"#, text) { return .demo }
        let next = removingPrefix(
            #"(?:follow[ -]up(?:\s+with)?|then|next,|now,?|also,?|there,|on that (?:page|tab)|in that (?:window|app))[,:]?\s+"#,
            from: text)
        if let (name, command) = unpunctuatedAppAction(next) {
            return .application(name: try applicationName(name), instruction: command)
        }
        let action = removingPrefix(
            #"(?:open(?:\s+up)?|launch|start|visit|go\s+to|browse\s+to|navigate\s+to|take\s+me\s+to|switch\s+to)\s+"#,
            from: next)
        let directed = action != next
        let site = removingPrefix(#"(?:the\s+)?(?:web\s*site|site)\s+"#, from: action)
        let websiteRequested = site != action
        let destination =
            websiteRequested
            ? site : removingPrefix(#"(?:the\s+)?(?:application|app)\s+"#, from: action)
        let (firstPart, remainder) = split(destination)
        var raw = firstPart
        if directed {
            // Speech recognizers can punctuate the destination as a whole
            // sentence or attach a polite qualifier to its name.
            raw = raw.replacingOccurrences(
                of: #"\s+(?:for me|in the background)$"#, with: "",
                options: [.regularExpression, .caseInsensitive])
        }
        let spoken = canonicalDots(raw)
        if let remainder, looksLikeSite(canonicalDots(remainder)), directed {
            throw UserIssue("Give one destination at a time. No app was read.")
        }
        if (directed || matches(#"^(?:https?://|www\.)"#, spoken) || !spoken.contains(" ")),
            looksLikeSite(spoken)
        {
            return .website(url: try website(spoken), instruction: remainder)
        }
        if directed {
            // Do not turn an unresolved site title into an application name.
            // Live handles a single public title before this ordinary route.
            if websiteRequested { throw invalidSite }
            // Instructions like "Open the first result" operate on this view.
            if matches(
                #"^(?:(?:the|an?|my|this|that|first|second|last|next|previous)\s+)+(?:\d+\s+)?(?:link|result|message|email|dialog|menu|item|button|file|folder|article|row|tab|page|window|document|attachment|draft)\b"#,
                raw)
            {
                return text == next ? .current : .followup(next)
            }
            guard !matches(#"^(?:visit|go\s+to|browse\s+to|navigate\s+to|take\s+me\s+to)\s+"#, next),
                !looksLikeSite(canonicalDots(destination))
            else { throw invalidSite }
            return .application(name: try applicationName(raw), instruction: remainder)
        }
        if matches(#"^(?:in|on|at)\s+"#, next), let remainder {
            let target = removingPrefix(#"(?:in|on|at)\s+"#, from: spoken)
            if looksLikeSite(target) {
                return .website(url: try website(target), instruction: remainder)
            }
            if !matches(#"^(?:this|the|my|that)\s+"#, target) {
                return .application(name: try applicationName(target), instruction: remainder)
            }
        }
        // "Play a game on chess.com" and "Summarise https://example.org".
        // Never navigate to a URL inside quoted prose or a value being entered.
        let trailing = canonicalDots(next)
        if matches(
            #"^(?:play|find|search|look\s+up|read|summari[sz]e|show|check|browse|visit|explain|research|watch)\s+"#,
            next),
            let end = trailing.range(
                of:
                    #"\s+(?:(?:(?:on|at|in|from|using)\s+)(?:https?://|www\.|[a-z0-9-]+\.)|https?://|www\.)\S+$"#,
                options: [.regularExpression, .caseInsensitive])
        {
            let site = removingPrefix(
                #"\s+(?:(?:on|at|in|from|using)\s+)?"#, from: String(trailing[end]))
            let goal = String(trailing[..<end.lowerBound])
            return .website(url: try website(site), instruction: goal)
        }
        if looksLikeSite(canonicalDots(next)),
            !matches(#"^(?:type|enter|paste|copy|write|insert|replace|fill|click|select)\b"#, next)
        {
            throw invalidSite
        }
        if matches(#"^(?:in|on|at)\s+(?!(?:this|the|my|that)\s+)"#, next)
            || matches(
                #"^(?:search|look up|find)\s+(?:in|on|using)\s+(?!(?:this|the|my|that)\s+)"#, next)
        {
            throw UserIssue("Use “In App Name, …” or “Open website and …” to specify the destination.")
        }
        if text != next { return .followup(next) }
        if matches(
            #"^(?:hello|thanks?|yes|no|hey|ok(?:ay)?|sure|do it|go ahead|cancel|stop|pause|continue|resume)[.!?]?$"#,
            text)
        {
            throw unclear
        }
        return .current
    }

    static func requestBody(_ text: String) -> String {
        let name = NSRegularExpression.escapedPattern(for: Brand.name)
        return removingPrefix(
            #"(?:(?:hey|hi|hello)(?:[!,\s]+|\.\s+))?(?:"# + name
                + #"(?:[!,\s]+|\.\s+))?(?:(?:can|could|would|will)\s+you\s+)?(?:please[,\s]+)?"#,
            from: text)
    }

    /// Recognise a whole user instruction, never a substring, UI label or model answer.
    /// Canonical output is independently checked by the engine before planning.
    public static func browserScroll(_ text: String) -> String? {
        let input = requestBody(text.trimmingCharacters(in: .whitespacesAndNewlines))
            .lowercased()
            .replacingOccurrences(
                of: #"[,.!?\s]+please[.!?\s]*$"#, with: "", options: .regularExpression
            )
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?").union(.whitespacesAndNewlines))
        var words = input.split(whereSeparator: \.isWhitespace)
        guard words.first == "scroll" else { return nil }
        words.removeFirst()
        func removePage() {
            if words.starts(with: ["the", "page"]) || words.starts(with: ["this", "page"]) {
                words.removeFirst(2)
            }
        }
        removePage()
        guard let direction = words.first, direction == "up" || direction == "down" else {
            return nil
        }
        words.removeFirst()
        removePage()
        let action = "Scroll \(direction)"
        if words.isEmpty || words == ["once"] { return action }
        if words == ["twice"] { return action + " 2 times" }
        guard words.count == 2, let number = words.first else { return nil }
        let numbers: [Substring] = [
            "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        ]
        let count =
            numbers.firstIndex(of: number).map { $0 + 1 }
            ?? (Int(number).flatMap { String($0) == number ? $0 : nil })
        guard let count, (1...10).contains(count),
            words.last == (count == 1 ? "time" : "times")
        else { return nil }
        return count == 1 ? action : "\(action) \(count) times"
    }

    /// Only an entire final command can interrupt, resume or cancel work.
    /// In particular the word “stop” inside a dictated value is ordinary text.
    public static func control(_ text: String) -> String? {
        let body = requestBody(text.trimmingCharacters(in: .whitespacesAndNewlines))
            .lowercased()
            .replacingOccurrences(
                of: #"[,.!?\s]+please[.!?\s]*$"#, with: "", options: .regularExpression
            )
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?").union(.whitespacesAndNewlines))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        switch body {
        case "stop", "stop all", "emergency stop", "pause all", "pause", "continue", "resume",
            "cancel", "stop listening", "cancel dictation", "finish workspace", "finish this workspace":
            return body
        default: return nil
        }
    }

    /// A microphone awaiting another command can hear side conversations.
    /// Require a direct request before considering an unaddressed phrase.
    public static func isVoiceCommand(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var request = requestBody(trimmed)
        request = removingPrefix(#"(?:then|now|follow[ -]up(?: with)?)[,:\s]+"#, from: request)
        if let (_, action) = unpunctuatedAppAction(request) {
            request = action
        } else if matches(#"^(?:in|on|at)\s+"#, request) {
            guard let command = split(request).1 else { return false }
            request = command
        }
        guard !request.isEmpty else { return false }
        if control(trimmed) != nil { return true }
        return matches(
            #"^(?:open|launch|start|visit|go to|browse to|navigate to|take me to|show|play|search|click|double[ -]click|highlight|scroll|zoom|press|select|type|enter|fill|find|look up|replace|read|summari[sz]e|explain|extract|list|describe|tell me|compare|draft|check|mark|add|switch|next tab|previous tab|close|pause|cancel|resume|continue|stop)\b"#,
            request)
            || matches(
                #"^(?:who|which|what|when|where|why|how)\b.*\b(?:this|here|screen|window|page|tab|selected|visible)\b"#,
                request)
    }

    /// A complete app name can delimit a goal even when dictation omitted
    /// punctuation. These are only candidate boundaries in the user's input.
    /// They carry no authority to open, read or operate on an application.
    package enum AppGoal {
        case explicit(String)
        case prefixes([Part])

        package struct Part {
            package let name: String
            package let goal: String
        }

        package static func usable(_ goal: String) -> Bool {
            let body = requestBody(goal)
            guard body.contains(where: \.isLetter), control(body) == nil else { return false }
            return !matches(
                #"^(?:yes|yeah|yep|no|nope|ok(?:ay)?|sure|(?:always )?allow|(?:i )?(?:approve|confirm|agree|accept|consent|authori[sz]e|permit|grant)|deny|decline|proceed|go ahead|do it|do that|send it|run it)\b"#,
                body)
        }
    }

    package static func appGoal(_ final: String) -> AppGoal? {
        guard final.unicodeScalars.count <= 4096,
            !final.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl
            })
        else { return nil }
        let text = requestBody(final.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let intro = text.range(of: #"^in\s+"#, options: [.regularExpression, .caseInsensitive])
        else { return nil }
        let body = text[intro.upperBound...]
        guard
            !matches(
                #"^(?:this|that|the|a|an|my|your|our|current|any|another|every|each|all)\b"#,
                String(body))
        else { return nil }
        // Existing destinations and clearly delimited actions stay on the
        // regular route. Never reinterpret a missing "Name Pro," as "Name".
        if body.contains(",") || body.contains(";") || unpunctuatedAppAction(text) != nil {
            guard case .application(_, let goal?) = try? parse(text) else { return nil }
            return .explicit(goal)
        }
        guard !looksLikeSite(canonicalDots(text)), !containsFileReference(text) else { return nil }
        var candidates: [AppGoal.Part] = []
        var index = body.startIndex
        // The existing 80-character literal-name limit bounds the number of
        // possible splits. Include a whole-name match as an ambiguity guard.
        while index < body.endIndex {
            let end = body[index...].firstIndex(where: \.isWhitespace) ?? body.endIndex
            let name = String(body[..<end])
            guard (try? applicationName(name)) == name else { break }
            index = body[end...].firstIndex(where: { !$0.isWhitespace }) ?? body.endIndex
            candidates.append(.init(name: name, goal: String(body[index...])))
        }
        guard candidates.first?.goal.isEmpty == false else { return nil }
        return .prefixes(candidates)
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func removingPrefix(_ pattern: String, from text: String) -> String {
        guard let range = text.range(of: "^" + pattern, options: [.regularExpression, .caseInsensitive])
        else { return text }
        return String(text[range.upperBound...])
    }

    /// A final transcript may omit the comma between a named app and
    /// an imperative. Keep subsequent clauses and quoted values intact.
    /// The name still goes through exact local resolution before observation.
    private static func unpunctuatedAppAction(_ text: String) -> (String, String)? {
        guard text.unicodeScalars.count <= 4096,
            let intro = text.range(of: #"^in\s+"#, options: [.regularExpression, .caseInsensitive]),
            let separator = text.range(
                of:
                    #"\s+(?=(?:please\s+)?(?:type|enter|fill|click|double[ -]click|select|press|scroll|drag|highlight)\s+\S)"#,
                options: [.regularExpression, .caseInsensitive],
                range: intro.upperBound..<text.endIndex)
        else { return nil }
        let name = String(text[intro.upperBound..<separator.lowerBound])
        guard (try? applicationName(name)) == name,
            !matches(
                #"^(?:this|that|the|a|an|my|your|our|current|any|another|every|each|all)\b|\b(?:then|and|to|please)\b"#,
                name)
        else { return nil }
        return (name, removingPrefix(#"please\s+"#, from: String(text[separator.upperBound...])))
    }

    private static func split(_ text: String) -> (String, String?) {
        let separator =
            #"(?:\s*[,;]\s*|\s+(?:and(?:\s+then)?|then|to)\s+|\.\s+(?=(?:then|and|please|play|click|read|summari[sz]e|find|type|search|show|scroll|check|open)\b))"#
        if let range = text.range(of: separator, options: [.regularExpression, .caseInsensitive]) {
            let rest = removingPrefix(
                #"(?:(?:and|then)\s+){0,2}"#, from: String(text[range.upperBound...]))
            return (String(text[..<range.lowerBound]), rest.isEmpty ? nil : rest)
        }
        return (text, nil)
    }

    private static func canonicalDots(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"\s+dot\s+|\s*\.\s+(?=(?:com|org|net|io|app|co|edu|gov|sg)\b)"#,
            with: ".", options: [.regularExpression, .caseInsensitive])
    }

    private static func looksLikeSite(_ text: String) -> Bool {
        matches(#"(?:[a-z0-9-]\.[a-z0-9-]|://|www\.|[/\\@]|(?:^|\s)https?:)"#, text)
    }

    private static let fileSuffix =
        #"(?:pdf|pages|numbers|key|docx?|xlsx?|pptx?|txt|text|csv|tsv|md|markdown|rst|app|zip|png|jpe?g|gif|tiff?|heic|webp|svg|mp[34]|mov|wav|aiff?|m4a|flac|ogg|opus|aac|m3u8?|rtf|html?|json|ya?ml|py|swift|js|log|env|local|internal|dmg|pkg|exe)"#

    /// A filename can look like a host after dictation normalizes "dot".
    /// Keep both spellings out of implicit navigation and public title searches.
    package static func containsFileReference(_ text: String) -> Bool {
        matches(#"(?:\.\s*|\s+dot\s+)"# + fileSuffix + #"(?![\w-]|\.[\w-])"#, text)
    }

    /// Only call on the name portion of a local request, never on file contents.
    package static func fileSpelling(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"(?: +dot +|\. +)("# + fileSuffix + #")\b"#, with: ".$1",
            options: [.caseInsensitive, .regularExpression])
    }

    static func applicationName(_ text: String) throws -> String {
        let name = text.trimmingCharacters(in: CharacterSet(charactersIn: ".?! ").union(.whitespaces))
        guard matches(#"^[\p{L}\p{N}][\p{L}\p{N} +&'’-]{0,79}$"#, name) else { throw unclear }
        return name
    }

    static func website(_ transcript: String) throws -> String {
        var name = transcript.trimmingCharacters(in: .whitespaces)
        if name.hasSuffix(".") || name.hasSuffix("!") { name.removeLast() }
        if name.hasSuffix("?"), !name.contains("/") { name.removeLast() }
        guard !name.isEmpty, name.utf8.count <= 2048,
            name.utf8.allSatisfy({ (33...126).contains($0) }),
            !matches(#"[\\@?#%]"#, name)
        else { throw invalidSite }
        if !name.contains("://") {
            if containsFileReference(name) {
                throw UserIssue(
                    "That looks like a local filename. For a website, include the full HTTPS address.")
            }
            name = "https://" + name
        }
        guard var parts = URLComponents(string: name), let host = parts.host?.lowercased(),
            let scheme = parts.scheme?.lowercased(), parts.user == nil, parts.password == nil,
            host.count <= 253, parts.port.map({ (1...65535).contains($0) }) ?? true,
            !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { throw invalidSite }
        let localFixture = scheme == "http" && host == "127.0.0.1" && parts.port != nil
        guard
            localFixture
                || (scheme == "https"
                    && matches(#"^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$"#, host))
        else { throw invalidSite }
        parts.scheme = scheme
        parts.host = host
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        guard let url = parts.string, url.utf8.count <= 2048, !url.contains("%"), !url.hasSuffix(":")
        else { throw invalidSite }
        return url
    }
}
