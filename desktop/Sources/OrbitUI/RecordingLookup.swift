import Foundation
import OrbitCore
import OrbitIPC

/// Resolve one explicit request in a fresh, signed-out context. Never send an
/// account identifier, microphone audio, cookies, screenshots or model output.
/// A public match is a proposal. A separate review still gates playback.
struct RecordingLookup: Sendable {
    private let client: EngineClient
    private let query: MusicRequest
    private let patterns: [String]

    static let origin = "https://open.spotify.com"

    @MainActor static func eligible(in studio: Studio) -> Bool {
        let settings = studio.preferences
        return studio.labels == ["PUBLIC"] && studio.externalLabels.contains("PUBLIC")
            && !settings.readOnly && !settings.excludedApps.contains(MusicService.spotify.bundle)
            && (settings.sites.isEmpty || settings.sites.contains(origin))
            && !settings.masks.contains { key, mask in
                mask.enabled && mask.count > 0
                    && (key == origin || key == "web" || key == "native:" + MusicService.spotify.bundle
                        || key.hasPrefix("display:"))
            }
    }

    @MainActor init?(_ request: MusicRequest, in studio: Studio) {
        guard request.service == .spotify, Self.eligible(in: studio) else { return nil }
        self.query = request
        self.client = studio.client
        self.patterns = studio.customPatterns.split(separator: "\n").map(String.init)
    }

    private struct Query: Encodable, Sendable {
        let requestId: String
        let title: String
        let artist: String
        let patterns: [String]
        let consent = "spotify_public_search_once"
    }

    private struct Cancel: Encodable, Sendable { let requestId: String }
    private struct Ended: Decodable, Sendable {}
    struct Candidate: Decodable, Sendable {
        let id: String
        let title: String
        let credits: [MusicTrack.Credit]
        let album: String
        let albumId: String
    }
    private struct Result: Decodable, Sendable { let candidates: [Candidate] }

    /// Multiple releases with different IDs can have the same title. Retain
    /// the returned order and propose only the first exact result. Its full
    /// identity and release must survive the user's device confirmation.
    static func proposal(_ rows: [Candidate], for request: MusicRequest) throws -> MusicTrack {
        let failure = UserIssue("No reliable release match in Spotify’s public catalog.")
        guard request.service == .spotify, (1...6).contains(rows.count) else { throw failure }
        var ids = Set<String>()
        var proposals = [MusicTrack]()
        for row in rows {
            let track = MusicTrack(
                id: row.id, title: row.title, artist: row.credits.first?.name ?? "",
                credits: row.credits,
                release: .init(id: row.albumId, name: row.album, alternatives: rows.count - 1))
            guard ids.insert(row.id).inserted, track.hasLinkedSpotifyCredits,
                SpotifyReference.validID(row.albumId), row.id != row.albumId,
                !row.credits.contains(where: { $0.id == row.albumId }),
                (1...180).contains(row.album.count), !row.album.allSatisfy(\.isWhitespace),
                !row.album.unicodeScalars.contains(where: {
                    $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
                }), request.matches(track)
            else { throw failure }
            proposals.append(track)
        }
        return proposals[0]
    }

    func find(_ request: MusicRequest, check: MusicCheck) async throws -> MusicTrack {
        guard request == query else { throw UserIssue("The recording request changed.") }
        let id = UUID().uuidString.lowercased()
        let params = Query(
            requestId: id, title: request.title, artist: request.artist, patterns: patterns)
        try await check()
        let response: Result
        do {
            response = try await withTaskCancellationHandler {
                try await client.call(
                    "find_recordings", params, as: Result.self, timeout: .seconds(21))
            } onCancel: {
                Task {
                    _ = try? await client.call("cancel_site", Cancel(requestId: id), as: Ended.self)
                }
            }
        } catch {
            try Task.checkCancellation()
            throw UserIssue("Couldn’t check the public Spotify catalog. No play command was sent.")
        }
        try await check()
        return try Self.proposal(response.candidates, for: request)
    }
}
