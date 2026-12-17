import Foundation

/// A filename predicate, never a path or a grant. Only a user selection
/// in the app supplies a filesystem root.
public struct LocalFileQuery: Equatable, Sendable {
    public enum Order: String, Codable, Sendable, CaseIterable {
        case recent, name, oldest
    }

    public let words: String
    public let extensions: [String]
    public let order: Order

    public init(words: String, extensions: [String] = [], order: Order = .recent) throws {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = words.split(whereSeparator: \.isWhitespace)
        let unsafe = CharacterSet(charactersIn: "/\\:*?[]{}").union(.controlCharacters)
        guard words.unicodeScalars.count <= 256, words.rangeOfCharacter(from: unsafe) == nil,
            parts.count <= 16, !parts.contains("."), !parts.contains(".."),
            extensions.count <= 32,
            extensions.allSatisfy({
                $0.range(of: #"^[a-zA-Z0-9]{1,16}$"#, options: .regularExpression) != nil
            })
        else { throw UserIssue("Use filename words without a path, wildcard or command.") }
        self.words = parts.joined(separator: " ")
        self.extensions = Array(Set(extensions.map { $0.lowercased() })).sorted()
        self.order = order
    }

    /// Small, local shortcut for explicit file requests, including offline use.
    /// A user can change every inferred filter before searching.
    public static func parse(_ text: String) throws -> Self? {
        let body = CommandIntent.requestBody(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let options: String.CompareOptions = [.regularExpression, .caseInsensitive]
        guard body.unicodeScalars.count <= 4096,
            let verb = body.range(
                of:
                    #"^(?:find|locate|where(?:'s| is| are)|look for|search for|show(?: me)?|list|reveal)\s+"#,
                options: options)
        else { return nil }
        var raw = String(body[verb.upperBound...])
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!? "))
        if raw.range(
            of:
                #"\b(?:website|page|tab|this window|this screen|this app|inbox|attachment|link|search result)s?\b|://|\b(?:on|at)\s+\S+\.\w+"#,
            options: options) != nil
        {
            return nil
        }
        let fileType =
            #"(?:txt|text|pdf|md|markdown|rtf|csv|tsv|docx?|xlsx?|pptx?|pages|numbers|zip|png|jpe?g|gif|heic|mp[34]|mov|wav|json|yaml|log|html)"#
        let fileHint =
            #"\b(?:files?|documents?|folders?|downloads|desktop|finder|on (?:my|this) (?:computer|mac)|(?!(?:text|pages|numbers|log)\b)"#
            + fileType + #"s?)\b"#
        guard raw.range(of: fileHint, options: options) != nil else { return nil }
        if let boundary = raw.range(
            of: #"(?:,|;|\s+(?:and|then)\s+)\s*(?:(?:and|then)\s+)*\w"#, options: options)
        {
            raw = String(raw[..<boundary.lowerBound])
        }
        let order: Order =
            raw.range(of: #"\b(?:oldest|earliest)\b"#, options: options) != nil
            ? .oldest
            : raw.range(of: #"\b(?:alphabetically|by name)\b"#, options: options) != nil
                ? .name : .recent
        raw = raw.replacingOccurrences(
            of:
                #"\s+(?:in|from|on|under)\s+(?:(?:the|my|this|a)\s+)?(?:desktop|downloads|documents|finder|mac|computer|folder)(?: folder)?\b.*$"#,
            with: "", options: options)
        if let quote = raw.range(of: #"[“"][^”"]+[”"]"#, options: options) {
            return try Self(words: String(raw[quote].dropFirst().dropLast()), order: order)
        }
        var extensions: [String] = []
        if let type = raw.range(of: #"(?<![\w.])"# + fileType + #"s?\b"#, options: options) {
            var suffix = raw[type].lowercased()
            if suffix.hasSuffix("s") && suffix != "pages" && suffix != "numbers" { suffix.removeLast() }
            switch suffix {
            case "markdown": extensions = ["md", "markdown"]
            case "text": extensions = ["txt", "text"]
            case "jpg", "jpeg": extensions = ["jpg", "jpeg"]
            default: extensions = [suffix]
            }
            raw.removeSubrange(type)
        }
        raw = raw.replacingOccurrences(
            of:
                #"(?<![\w.-])(?:my|the|an?|me|all|most recent|latest|newest|oldest|earliest|recent|files?|documents?|folders?|downloads|desktop|called|named|containing|with the name|by name|alphabetically)(?![\w.-])"#,
            with: " ", options: options)
        return try Self(words: raw, extensions: extensions, order: order)
    }
}
