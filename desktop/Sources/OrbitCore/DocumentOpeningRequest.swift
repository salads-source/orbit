import Foundation

/// A local filename search. Text never supplies a folder, URL or application path.
package struct DocumentOpeningRequest: Sendable, Equatable {
    package enum Application: String, Sendable {
        case preview = "Preview"
        case textEdit = "TextEdit"
        case reader = "PDF Reader"

        package var extensions: [String] {
            switch self {
            case .preview: ["pdf"] + images
            case .textEdit: ["txt", "text"]
            case .reader: ["pdf"]
            }
        }
    }
    package static let images = ["png", "jpg", "jpeg", "gif", "tif", "tiff"]
    package let application: Application
    package let search: LocalFileQuery
    /// Only a plain description can have a near match. Never reinterpret a
    /// quoted title, an explicit name or an extension supplied by the user.
    package let suggestNames: Bool
    private let hasExtension: Bool
    private let exactName: String?

    package func matchesExactly(_ relative: String) -> Bool {
        guard let exactName, !search.words.isEmpty else { return false }
        let file = (relative as NSString).lastPathComponent
        guard search.extensions.contains((file as NSString).pathExtension.lowercased()) else {
            return false
        }
        let name = hasExtension ? file : (file as NSString).deletingPathExtension
        return name.caseInsensitiveCompare(exactName) == .orderedSame
    }

    package static func parse(_ input: String) throws -> Self? {
        let options: String.CompareOptions = [.caseInsensitive, .regularExpression]
        let issue = UserIssue(
            "Name one local PDF, an image for Preview or a plain text file for TextEdit. Leave out paths and additional steps."
        )
        guard input.utf8.count <= 16384 else { throw issue }
        var text = CommandIntent.requestBody(input.trimmingCharacters(in: .whitespacesAndNewlines))
        func remove(_ pattern: String) -> Bool {
            guard let match = text.range(of: pattern, options: options) else { return false }
            text.removeSubrange(match)
            return true
        }
        _ = remove(#"(?:\s+please)?[.!?]?$"#)
        let appName = #"(?:(?:Apple\s+)?(?:Preview|Text\s*Edit)(?:\.app)?|(?:the\s+)?(?:PDF\s+)?Reader)"#
        func takeApplication(_ pattern: String) -> Application? {
            guard let match = text.range(of: pattern, options: options) else { return nil }
            let name = text[match]
            text.removeSubrange(match)
            if name.localizedCaseInsensitiveContains("Reader") { return .reader }
            return name.localizedCaseInsensitiveContains("Preview") ? .preview : .textEdit
        }
        let leading = takeApplication(
            #"^(?:(?:open|launch)\s+"# + appName
                + #"(?:\s*,\s*|\s+)(?:(?:and\s+)?then\s+|and\s+|to\s+)?|in\s+"# + appName
                + #"[,\s]+)(?=open\s+)"#)
        let finding = remove(#"^(?:find|locate)\s+"#)
        let reviewing =
            !finding && text.range(of: #"^(?:review|read)\s+.*\bpdf\b"#, options: options) != nil
            && remove(#"^(?:read|review)\s+"#)
        guard finding || reviewing || remove(#"^open(?:\s+up)?\s+"#) else { return nil }
        let trailing = takeApplication(#"\s+(?:in|with|using)\s+"# + appName + "$")
        if let leading, let trailing, leading != trailing { throw issue }
        let namedApp = leading ?? trailing
        if namedApp == nil,
            text.range(
                of: #"^(?:(?:the\s+)?(?:web\s*site|site)(?:\s+(?:for|named|called))?\s+)?https?://"#,
                options: options) != nil
        {
            return nil
        }
        text = CommandIntent.fileSpelling(text)
        let textFile =
            text.range(
                of: #"\.(?:txt|text)\b|\b(?:txt|(?:plain\s+)?text\s+(?:file|document))\b"#,
                options: options) != nil
        let previewFile =
            text.range(
                of: #"\.(?:pdf|png|jpe?g|gif|tiff?)\b|\b(?:PDF|PNG|JPEG|JPG|GIF|TIFF)\b"#,
                options: options) != nil
        // Unrecognized local formats must not turn a private filename into
        // a website lookup or a question for a remote planner.
        let localHint =
            text.range(
                of:
                    #"^(?:file:|[~/\\]|\.\.?[/\\]|(?:(?:my|the|a)\s+)?(?:local\s+)?(?:document|file|folder)(?:\s|$))|\.(?:sh|zsh|command|scpt|workflow|rtf|rtfd|docx?|pages|md|csv|json|exe|dmg|pkg)(?:$|\s)"#,
                options: options) != nil
            || text.range(of: #"\s+(?:in|with|using)\s+"# + appName + #"\b"#, options: options) != nil
        if finding
            && !remove(
                #"(?:,\s*|\s+(?:and(?:\s+then)?|then)\s+)open(?:\s+(?:it|that|the\s+(?:document|file)))?$"#
            )
        {
            if (textFile || previewFile || namedApp != nil || localHint),
                text.range(of: #"\bopen\b"#, options: options) != nil
            {
                throw issue
            }
            return nil
        }
        guard namedApp != nil || textFile || previewFile else {
            if localHint { throw issue }
            return nil
        }
        let pdf = text.range(of: #"\bpdf\b"#, options: options) != nil
        if reviewing, namedApp != nil && namedApp != .reader { throw issue }
        let application = namedApp ?? (textFile ? .textEdit : pdf ? .reader : .preview)
        guard !text.isEmpty, text.utf8.count <= 256,
            text.rangeOfCharacter(from: .controlCharacters) == nil,
            text.range(
                of:
                    #"[/\\:;?*%<>|]|\.\.|\b(?:then|afterwards|before|instead)\b|\b(?:and|also)\s+(?:open|send|read|upload|copy|download|delete|edit|change|move|share|print|save|show|summari[sz]e)\b"#,
                options: options) == nil
        else { throw issue }
        var types = application.extensions
        let kindPattern =
            #"(?:plain\s+text|text|txt|pdf|png|jpe?g|gif|tiff?|image|photo|picture|document|file)"#
        // “Find the document … and open it” explicitly separates the search
        // object from the action. Require a full filename for this shorthand.
        let findAndOpen =
            finding && text.range(of: #"^the\s+(?:document|file)\s+"#, options: options) != nil
        // An article can be part of a filename, including in dictation.
        // Strip it only when it qualifies an explicit document type.
        let hasArticle = remove(#"^(?:the|an?|my|this)\s+(?="# + kindPattern + #"(?=\s|$))"#)
        // Find both "My Notes.txt" and "Notes.txt" for a possessive.
        // Only the full name can be a hands-free exact match.
        let possessive = !hasArticle && remove(#"^my\s+"#)
        var explicitName = false
        // A literal "Document Checklist.pdf" has a real first word. Do
        // not silently turn it into permission to open "Checklist.pdf".
        let literalFile =
            !hasArticle && types.contains((text as NSString).pathExtension.lowercased())
            && text.range(
                of: "^" + kindPattern + #"\s+(?:(?:file|image|document)\s+)?(?:called|named|titled)\s+"#,
                options: options) == nil
        if !literalFile,
            let prefix = text.range(of: "^" + kindPattern + #"(?=\s|$)"#, options: options)
        {
            let kind = text[prefix].lowercased().split(separator: " ").last
            switch kind {
            case "pdf": types = ["pdf"]
            case "image", "photo", "picture": types = images
            case "jpg", "jpeg": types = ["jpg", "jpeg"]
            case "tif", "tiff": types = ["tif", "tiff"]
            case "png": types = ["png"]
            case "gif": types = ["gif"]
            case "text", "txt": types = Application.textEdit.extensions
            default: break
            }
            guard Set(types).isSubset(of: application.extensions) else { throw issue }
            text.removeSubrange(prefix)
            explicitName =
                text.range(
                    of: #"^\s+(?:(?:file|document|image)\s+)?(?:called|named|titled)\s+"#,
                    options: options) != nil
            _ = remove(#"^\s+(?:(?:file|document|image)(?:\s+|$))?(?:(?:called|named|titled)\s+)?"#)
            if text.isEmpty {
                return Self(
                    application: application,
                    search: try LocalFileQuery(words: "", extensions: types),
                    suggestNames: false, hasExtension: false,
                    exactName: nil)
            }
        }
        if let first = text.first, let end = ["\"": "\"", "“": "”", "'": "'", "‘": "’"][String(first)] {
            guard text.count > 2, text.hasSuffix(end) else { throw issue }
            text = String(text.dropFirst().dropLast())
            explicitName = true
        }
        guard !text.isEmpty, !text.hasPrefix("."), !text.hasPrefix("~"),
            text.filter({ $0 == "." }).count <= 1,
            text.range(of: #"^[\p{L}\p{M}\p{N} ()&_'’.-]+$"#, options: options) != nil
        else { throw issue }
        let ext = (text as NSString).pathExtension.lowercased()
        if text.contains(".") {
            guard types.contains(ext) else { throw issue }
            types = [ext]
        }
        // The search may omit articles and collapse spaces. A reusable grant
        // must never silently open a shorter or differently spaced filename.
        let qualified = explicitName || (findAndOpen && !ext.isEmpty)
        let exact = hasArticle && !qualified ? nil : (possessive ? "my " : "") + text
        return Self(
            application: application,
            search: try LocalFileQuery(words: text, extensions: types),
            suggestNames: !explicitName && ext.isEmpty && text.contains(" "),
            hasExtension: !ext.isEmpty,
            exactName: exact)
    }
}
