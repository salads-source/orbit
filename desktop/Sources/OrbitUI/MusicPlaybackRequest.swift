import Foundation
import OrbitCore

enum MusicService: String, Sendable {
    case spotify = "Spotify"
    case music = "Apple Music"

    var bundle: String { self == .spotify ? "com.spotify.client" : "com.apple.Music" }
    var application: String { self == .spotify ? "Spotify" : "Music" }
}

/// Only explicitly addressed requests. A foreground webpage, app title, or
/// the current player can never nominate a provider or supply a track.
struct MusicPrompt: Equatable, Sendable {
    let service: MusicService
    let title: String
    let artist: String?

    var request: MusicRequest? {
        artist.map { MusicRequest(service: service, title: title, artist: $0) }
    }

    static func parse(_ text: String) throws -> Self? {
        guard text.count <= 1500 else { return nil }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(
                of:
                    #"(?i)^(?:hey,?\s+)?(?:orbit[,:]?\s+)?(?:(?:can|would|could)\s+you\s+)?(?:please\s+)?"#,
                with: "", options: .regularExpression
            )
            .replacingOccurrences(
                of: #"(?i)(?:,\s*please|\s+please)?[.!?]?$"#, with: "", options: .regularExpression)
        let service: MusicService
        let song: String
        if let parts = body.wholeMatch(
            of:
                #/(?i)(?:open|start|launch)\s+(?:the\s+)?(spotify|apple music|music)(?:\s+app)?(?:,?\s+(?:and |then |and then )?)(?:play|start playing|put on|listen to)\s+(.+)/#
        ) {
            service = parts.1.lowercased() == "spotify" ? .spotify : .music
            song = String(parts.2)
        } else if let parts = body.wholeMatch(
            of:
                #/(?i)(?:play|start playing|put on|listen to)\s+(.+)\s+(?:in|on|using|with)\s+(?:the\s+)?(spotify|apple music|music)(?:\s+app)?/#
        ) {
            service = parts.2.lowercased() == "spotify" ? .spotify : .music
            song = String(parts.1)
        } else {
            // A named player with extra instructions is never a game or
            // website lookup. Plain "open <app>" belongs to normal routing.
            if body.range(
                of:
                    #"(?i)^(?:(?:open|start|launch)\s+(?:the\s+)?(?:spotify|apple music|music)(?:\s+app)?[,\s].*\b(?:play|start playing|put on|listen to)\b|(?:play|start playing|put on|listen to)\s+.+\s+(?:on|in|using|with)\s+(?:the\s+)?(?:spotify|apple music|music)(?:[\s,]|$))"#,
                options: .regularExpression) != nil
            {
                throw unclear
            }
            return nil
        }
        guard safe(song),
            !text.unicodeScalars.contains(where: {
                $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
            })
        else { throw unclear }
        if let quoted = song.wholeMatch(of: #/(?i)("[^"]+"|“[^”]+”|'[^']+'|‘[^’]+’)(?:\s+by\s+(.+))?/#) {
            return try Self(
                service: service, title: field(quoted.1),
                artist: quoted.2.map { try artistName(String($0)) })
        }
        guard !additionalCommand(song) else { throw unclear }
        if let parts = song.wholeMatch(of: #/(?i)(.+?)\s+by\s+(.+)/#) {
            return try Self(service: service, title: field(parts.1), artist: artistName(String(parts.2)))
        }
        guard song.range(of: #"(?i)(?:^by\b|\bby$)"#, options: .regularExpression) == nil else {
            throw unclear
        }
        return try Self(service: service, title: field(song[...]), artist: nil)
    }

    private static func safe(_ text: String) -> Bool {
        guard !CommandIntent.containsFileReference(text),
            text.range(
                of: #"(?i)(?:file:|\\|(?:^|[\s“"‘'])(?:~/|\.\.?/|/)|/[^/]+/)"#,
                options: .regularExpression) == nil
        else { return false }
        return text.range(
            of:
                #"(?i)(?:https?:|www\.|spotify:|://|[;<>@]|\b[\w-]+\.[a-z]{2,}\b|\b(?:on|in|using|with)\s+(?:spotify|apple music|music)\b|\bthen\b|\band\s+(?:play|put on|listen to|open|start|send|buy|click|add|delete|share|install|search|launch|go)\b)"#,
            options: .regularExpression) == nil
    }

    /// With session consent an artist lookup can happen immediately. Keep
    /// any second instruction out of the player's search, including dictation
    /// separated only by punctuation. Quoted titles are handled separately.
    private static func additionalCommand(_ text: String) -> Bool {
        text.range(
            of:
                #"(?i)(?:\b(?:and|also)\s+|[,.!?]\s+)(?:please\s+)?(?:read|tell me|show|find|summari[sz]e|write|text|copy|edit|create|move|rename|trash|remove|save|download|upload|email|reply|message|post|print|check|close|pause|stop|resume|play|open|launch|start|send|buy|click|add|delete|share|install|search|go)\b"#,
            options: .regularExpression) != nil
    }

    static func artistName(_ raw: String) throws -> String {
        guard raw.count <= 130, safe(raw), !additionalCommand(raw),
            !raw.unicodeScalars.contains(where: {
                $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
            }),
            raw.range(of: #"(?i)(?:^by\s|\s(?:by|using)\s)"#, options: .regularExpression) == nil
        else {
            throw unclear
        }
        return try field(raw[...])
    }

    static var unclear: UserIssue {
        UserIssue(
            "Name one song and artist. Try “Play [song] by [artist] on Spotify” or name Apple Music.")
    }

    private static func field(_ text: Substring) throws -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for (left, right) in [("\"", "\""), ("“", "”"), ("‘", "’"), ("'", "'")] {
            if value.count > 1, value.hasPrefix(left), value.hasSuffix(right) {
                value = String(value.dropFirst().dropLast())
                break
            }
        }
        guard value.count <= 120, value.rangeOfCharacter(from: .alphanumerics) != nil,
            value.rangeOfCharacter(from: CharacterSet(charactersIn: "\"“”")) == nil
        else { throw unclear }
        return value
    }

}

/// Playback and search APIs accept only a complete, artist-qualified command.
struct MusicRequest: Equatable, Sendable {
    let service: MusicService
    let title: String
    let artist: String

    static func parse(_ text: String) throws -> MusicRequest? {
        guard let prompt = try MusicPrompt.parse(text) else { return nil }
        guard let request = prompt.request else { throw MusicPrompt.unclear }
        return request
    }

    static func same(_ a: String, _ b: String) -> Bool {
        func folded(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .precomposedStringWithCanonicalMapping.lowercased()
        }
        return folded(a) == folded(b)
    }

    func matches(_ track: MusicTrack) -> Bool {
        Self.same(title, track.title) && Self.same(artist, track.artist)
    }

    func exact(_ tracks: [MusicTrack]) throws -> MusicTrack {
        let matches = tracks.filter { !$0.id.isEmpty && self.matches($0) }
        guard let first = matches.first else {
            throw UserIssue(
                "No exact title and artist match in \(service.rawValue). Check the spelling or select the track yourself."
            )
        }
        guard matches.allSatisfy({ $0.id == first.id }) else {
            throw UserIssue(
                "More than one version matched. Choose the recording in \(service.rawValue).")
        }
        return first
    }
}

struct MusicTrack: Equatable, Sendable {
    let id: String
    let title: String
    let artist: String
}
