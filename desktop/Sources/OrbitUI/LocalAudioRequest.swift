import Foundation
import OrbitCore

/// Only an explicit local request or an audio filename can authorize the picker.
/// Never send an ambiguous local filename to the public title resolver.
enum LocalAudioRequest: Equatable, Sendable {
    case play(String?)
    case pause, resume, stop

    static let formats = ["wav", "aif", "aiff", "mp3", "m4a"]
    static let invalid = UserIssue(
        "Name one local WAV, AIFF, MP3 or M4A recording without a path. Choose it in Orbit.")
    private static let options: String.CompareOptions = [.caseInsensitive, .regularExpression]

    static func parse(_ text: String) throws -> Self? {
        let raw = LiveRequest.normalized(text)
        guard raw.unicodeScalars.count <= 4096 else { throw invalid }
        var body = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let endsInQuote = body.hasSuffix("\"") || body.hasSuffix("”")
        if let last = body.last, ".!?".contains(last) { body.removeLast() }
        if let control = body.wholeMatch(
            of: #/(?i)(pause|resume|stop) (?:the )?(?:local )?(?:audio|music|song|track|playback)/#)
        {
            switch control.1.lowercased() {
            case "pause": return .pause
            case "resume": return .resume
            default: return .stop
            }
        }
        guard
            let verb = body.range(
                of: #"^(?:play|start playing|listen to|put on)\s+"#, options: options)
        else { return nil }
        body.removeSubrange(verb)
        let prefix = body.range(
            of:
                #"^(?:(?:the|my|a|an)\s+)?(?:local\s+(?:audio|music|recording|song|track|file)(?:\s+file)?|(?:audio|music|sound)\s+file)(?:\s+(?:called|named))?(?:\s+|$)"#,
            options: options)
        if let prefix { body.removeSubrange(prefix) }
        let suffix = body.range(
            of: #"\s+(?:from|in) (?:my |the )?(?:local files|files|local library|local folder)$"#,
            options: options)
        if let suffix { body.removeSubrange(suffix) }
        body = CommandIntent.fileSpelling(body)
        let filename = body.range(of: #"\.(?:wav|aiff?|mp3|m4a)\b"#, options: options) != nil
        guard prefix != nil || suffix != nil || filename else {
            if !body.contains("://") && CommandIntent.containsFileReference(body) { throw invalid }
            return nil
        }
        if body.isEmpty, prefix != nil { return .play(nil) }
        if filename && prefix == nil {
            body = body.replacingOccurrences(of: #"^(?:my|the)\s+"#, with: "", options: options)
        }
        if body.count >= 2,
            (body.hasPrefix("\"") && body.hasSuffix("\""))
                || (body.hasPrefix("“") && body.hasSuffix("”"))
        {
            body = String(body.dropFirst().dropLast())
            // Dictation can place the sentence mark inside the final quote.
            // Leave punctuation in the middle of a title or request untouched.
            if endsInQuote, let mark = body.last, ".!?".contains(mark) { body.removeLast() }
        }
        guard body.utf8.count <= 255, body.split(separator: " ").count <= 16,
            body.range(
                of: #"^[\p{L}\p{N}][\p{L}\p{N}\p{M} ,_'’&()\-]*(?:\.(?:wav|aiff?|mp3|m4a))?$"#,
                options: options) != nil,
            body.range(
                of: #"\b(?:then|and (?:play|open|click|send|delete|post|upload|buy|run|launch))\b"#,
                options: options) == nil
        else { throw invalid }
        return .play(body)
    }

    func matches(_ url: URL) -> Bool {
        guard case .play(let name) = self, Self.formats.contains(url.pathExtension.lowercased()) else {
            return false
        }
        guard let name else { return true }
        let value =
            (name as NSString).pathExtension.isEmpty
            ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
        return value.caseInsensitiveCompare(name) == .orderedSame
    }
}
