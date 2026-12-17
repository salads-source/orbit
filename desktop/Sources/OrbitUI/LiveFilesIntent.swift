import Foundation
import OrbitCore

/// Recognise a local file request before ordinary website/app planning. A
/// recognised but incomplete request must never hand paths to that fallback.
enum LiveFileIntent: Equatable {
    case change(FileInstruction)
    case undo

    private static let options: String.CompareOptions = [.caseInsensitive, .regularExpression]
    private static let syntax = UserIssue(
        "Name one file relative to your folder. Try “Rename notes.txt to draft.txt” or “Create notes.txt with text Hello”."
    )

    static func parse(_ input: String) throws -> Self? {
        let line = LiveRequest.normalized(input)
        let head = String(line.prefix(4096))
        if head.range(
            of:
                #"^undo (?:the |my )?(?:last )?file (?:change|edit|move|rename|creation|operation)[.!]?$"#,
            options: options) != nil
        {
            guard head == line else { throw syntax }
            return .undo
        }
        guard
            let command = head.range(
                of:
                    #"^(?:move|rename|trash|delete|remove|create|write|replace|edit|overwrite|copy|append|save|update|make)\b"#,
                options: options)
        else { return nil }
        let verb = head[command].lowercased()
        var body = String(head[command.upperBound...]).trimmingCharacters(in: .whitespaces)
        let boundary =
            body.range(of: " with text ", options: .caseInsensitive)?.lowerBound ?? body.endIndex
        let original = String(body[..<boundary])
        // Quotes denote literal names. A dictated extension in the path
        // must not change a matching phrase inside the requested file text.
        let object = original.contains("\"") ? original : CommandIntent.fileSpelling(original)
        if original.contains("\"") {
            let parts = original.components(separatedBy: "\"")
            for index in parts.indices where index.isMultiple(of: 2) {
                guard CommandIntent.fileSpelling(parts[index]) == parts[index] else { throw syntax }
            }
        }
        body = object + body[boundary...]
        let marker = body.range(
            of: #"^(?:(?:a|the|my|this|an|new|empty) ){0,3}(?:text )?file(?: (?:called|named))?\s+"#,
            options: options)
        // “Move up”, “replace the search text” and “create a new tab”
        // belong to other tools. Require a file reference, not just a verb.
        let fileClue =
            #"\b(?:files?|folders?|director(?:y|ies)|filenames?)\b|[\\/]|(?:^|\s)\.[^\s]|[\p{L}\p{N}_*-]\.[\p{L}\p{N}_-]+\b"#
        let quotedPaths =
            body.hasPrefix("\"") && ["move", "rename", "trash", "create", "edit"].contains(verb)
        guard marker != nil || quotedPaths || object.range(of: fileClue, options: options) != nil else {
            if CommandIntent.containsFileReference(original) { throw syntax }
            return nil
        }
        guard head == line, line.utf8.count <= 8192,
            !line.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
            body.range(
                of:
                    #";|\b(?:and then|then|after that|unless|if)\b|\band (?:open|move|rename|edit|delete|trash|create|replace|send|copy)\b"#,
                options: options) == nil
        else { throw syntax }
        let empty = marker.map { body[$0].lowercased().contains("empty ") } ?? false
        if let marker { body.removeSubrange(marker) }
        guard !body.isEmpty else { throw syntax }
        // A recognizer may supply sentence punctuation after a complete
        // name. Never strip punctuation from new file contents.
        if ["move", "rename", "trash"].contains(verb),
            body.range(of: #"(?:\.[\p{L}\p{N}_-]+|")[.!]$"#, options: options) != nil
        {
            body.removeLast()
        }
        let change: FileInstruction
        switch verb {
        case "move", "rename":
            if verb == "move",
                let ending = body.range(
                    of: #" to (?:the )?(?:orbit )?trash[.!]?$"#, options: options)
            {
                change = try exact("trash " + body[..<ending.lowerBound])
            } else if verb == "move",
                let separator = body.range(
                    of: #" (?:into (?:the folder )?|to (?:the )?folder )"#, options: options)
            {
                let from = String(body[..<separator.lowerBound])
                let folder = try unquote(String(body[separator.upperBound...]))
                let name = (try unquote(from) as NSString).lastPathComponent
                change = try exact("move \(from) to \"\(folder)/\(name)\"")
            } else {
                change = try exact(verb + " " + body)
                if verb == "move", (change.destination as NSString).pathExtension.isEmpty,
                    !body.hasSuffix("\"")
                {
                    throw UserIssue(
                        "Give the full destination name, or say “Move notes.txt into Archive”.")
                }
            }
        case "trash": change = try exact("trash " + body)
        case "create", "edit", "replace":
            if verb == "create"
                && (empty
                    || body.range(
                        of: #"^[\p{L}\p{N}_/ -]+\.(?:txt|md|csv|tsv|text|rst|log)$"#, options: options)
                        != nil)
            {
                guard body.range(of: #" with text\b"#, options: options) == nil else { throw syntax }
                change = FileInstruction(emptyFile: try unquote(body))
            } else {
                change = try exact((verb == "create" ? "create " : "replace ") + body)
            }
        case "delete", "remove":
            throw UserIssue("For a recoverable change, say “Trash” followed by one exact file name.")
        default: throw syntax
        }
        let primary = change.operation == .create ? change.destination : change.source
        guard marker != nil || quotedPaths || !(primary as NSString).pathExtension.isEmpty else {
            throw syntax
        }
        for path in [change.source, change.destination] where !path.isEmpty {
            guard path.utf8.count <= 2048,
                !path.contains(where: { "*?<>|:\"\\\u{2028}\u{2029}".contains($0) }),
                path.range(of: #"\.[\p{L}\p{N}_-]+(?:\s|,)"#, options: options) == nil
                    || body.contains("\"\(path)\""),
                path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                    !$0.isEmpty && $0.utf8.count <= 255 && !$0.hasPrefix(".") && !$0.hasPrefix("~")
                        && !$0.hasSuffix(".")
                        && $0 == $0.trimmingCharacters(in: .whitespaces)
                }),
                !path.lowercased().hasPrefix("orbit trash/")
            else { throw syntax }
        }
        return .change(change)
    }

    private static func exact(_ line: String) throws -> FileInstruction {
        guard let value = try? FileInstruction(line) else { throw syntax }
        return value
    }

    private static func unquote(_ part: String) throws -> String {
        var path = part.trimmingCharacters(in: .whitespaces)
        if path.hasPrefix("\""), path.hasSuffix("\""), path.count > 1 {
            path = String(path.dropFirst().dropLast())
        }
        guard !path.isEmpty, !path.contains("\"") else { throw syntax }
        return path
    }
}

private extension FileInstruction {
    init(emptyFile: String) {
        operation = .create
        source = ""
        destination = emptyFile
        text = ""
    }
}
