import Foundation
import Observation
import OrbitCore

struct FileMatch: Codable, Identifiable, Equatable, Sendable {
    let relative: String
    let size: Int64
    let modified: TimeInterval
    let stamp: String
    var id: String { stamp }

    var canPreview: Bool {
        let suffix = (relative as NSString).pathExtension.lowercased()
        return size <= 16 * 1024
            && ["txt", "text", "md", "markdown", "rst", "csv", "tsv"].contains(suffix)
    }
}

struct FileResults: Decodable, Equatable, Sendable {
    let matches: [FileMatch]
    var suggestions: [FileMatch]? = nil
    let scanned: Int
    let truncated: Bool
}

struct FilteredExcerpt: Decodable, Equatable, Sendable {
    let excerpt: String
    let truncated: Bool
    let labels: [String]
}

/// One deliberate selection from this review's folder. Never serialized
/// into model context, which receives only numbered filtered excerpts.
struct ReviewedFile: Equatable, Identifiable {
    let match: FileMatch
    let detail: FilteredExcerpt
    var id: String { match.stamp }
}

struct FileSearch: Encodable, Sendable {
    let folder: String
    let query: String
    let extensions: [String]
    let order: LocalFileQuery.Order
    let policy: Policy
    var suggestNames: Bool? = nil
}

struct FileCheck: Encodable, Sendable {
    let folder: String
    let relative: String
    let stamp: String
    let excerpt: Bool
    let policy: Policy
}

/// No defaults, persistence, event history, or remote IPC. A review exists
/// only while this exact command remains open.
@MainActor @Observable final class LocalInquiry {
    enum Phase: Equatable {
        case thinking, outline, filters, matches, excerpt, writing, draft, answer, permission, provider
    }
    let request: String
    let session: UUID
    let foreground: UUID
    var proposal: TaskOutline?
    var comparisonApps: [String: CommandApp] = [:]
    var answering = false
    var answerProvider: ProviderKind?
    var phase = Phase.thinking
    var folder: URL?
    var words = ""
    var extensions = ""
    var order = LocalFileQuery.Order.recent
    var results: FileResults?
    var selection: FileMatch?
    var evidence: FilteredExcerpt?
    var extraFiles = [ReviewedFile]()
    var availableFiles: [FileMatch] {
        guard let selection, evidence != nil, directSource == nil, extraFiles.count < 3,
            let results, results.matches.contains(selection)
        else { return [] }
        let taken = Set(extraFiles.map(\.id) + [selection.stamp])
        return results.matches.filter { $0.canPreview && !taken.contains($0.stamp) }
    }
    var body = ""
    var error: String?
    var reviewedBody: String?
    var dataLabels: Set<String> = ["PUBLIC"]
    var directSource: DraftSource?
    var sources: [DraftSource] = []
    var included: Set<String> = []
    var requestOnly = false
    var planner: ProviderKind
    var pending: SuggestionReview?
    var inFlight: String?
    var budget: SequenceBudget
    var spentCalls = 0
    var spentTokens = 0
    var unusable = false
    var busy = false
    @ObservationIgnored var work: Task<Void, Never>?
    @ObservationIgnored var expiry: Task<Void, Never>?
    @ObservationIgnored weak var precedingRun: DestinationRun?

    init(studio: Studio, request: String) {
        self.request = request
        planner = studio.preferences.provider == .mock ? .apple : studio.preferences.provider
        budget = SequenceBudget(studio.preferences)
        session = studio.commandSession
        foreground = studio.foregroundRevision
    }

    func configure(_ value: TaskOutline) {
        proposal = value
        answering = value.answer
        if let query = value.search, value.beforeSearch == nil {
            words = query.words
            extensions = query.extensions.joined(separator: ", ")
            order = query.order
            phase = .filters
        } else {
            phase = .outline
        }
    }

    func chargeLocalModel(tokens: Int) throws {
        guard tokens > 0 else { throw UserIssue("Missing model usage. Start a new command.") }
        try budget.consumeLocalStep(tokens: tokens)
        spentCalls += 1
        spentTokens += tokens
    }

    func current(_ studio: Studio) -> Bool {
        studio.inquiry === self && session == studio.commandSession
            && ContinuousClock.now < budget.deadline
            && studio.target == "automatic" && studio.followup == nil && studio.canDispatch
            && studio.orderedRun == nil && studio.pendingRemote == nil
            && !studio.snapshot.stopped
    }

    func discardResults() {
        answerProvider = nil
        included = []
        requestOnly = false
        error = nil
        results = nil
        selection = nil
        evidence = nil
        extraFiles.removeAll()
        body = ""
        reviewedBody = nil
        phase = .filters
    }

    func showResponse(_ text: String, provider: ProviderKind) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UserIssue("The planner returned no usable text.")
        }
        body = text
        reviewedBody = nil
        if answering {
            answerProvider = provider
            phase = .answer
            precedingRun?.reviewStatus = .answered
        } else {
            phase = .draft
        }
    }

    func clear() {
        expiry?.cancel()
        expiry = nil
        work?.cancel()
        work = nil
        busy = false
        discardResults()
        folder = nil
        directSource = nil
        sources = []
        pending = nil
        inFlight = nil
        proposal = nil
        comparisonApps.removeAll()
        answering = false
        words = ""
    }

    func filters() throws -> LocalFileQuery {
        let types = extensions.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map {
            $0.hasPrefix(".") ? String($0.dropFirst()) : String($0)
        }
        return try LocalFileQuery(words: words, extensions: types, order: order)
    }

    /// The URL has no recipient and exactly one encoded body field. Even
    /// pasted query delimiters, CRLF and header text stay inside that field.
    static func mailDraft(_ text: String) throws -> URL {
        let safe = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            text.unicodeScalars.count <= 4096,
            !text.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
                    && !["\n", "\r", "\t"].contains($0)
            }),
            let encoded = text.addingPercentEncoding(withAllowedCharacters: safe),
            encoded.count <= 16_384, let url = URL(string: "mailto:?body=" + encoded)
        else { throw UserIssue("Use a shorter plain-text message body.") }
        return url
    }
}
