import CryptoKit
import Foundation
import OrbitCore
import OrbitIPC

/// Opt-in, public-source synthesis comparison. Each provider receives the
/// identical, already filtered excerpts. No model is given an action tool.
@MainActor final class CatalogueCheck {
    typealias Failure = OrbitOpenAICheck.Failure
    static let local = "--review-public-catalogues"
    static let paid = "--approve-six-catalogue-answers-usd-0.25"
    static let origin = "https://www.gutenberg.org"
    static let instruction =
        "Read my book club file on this Mac and the catalogue at destination-1.invalid, then tell me which group is assigned to the author of this book."
    static let authors = ["Jane Austen", "Lewis Carroll", "Herman Melville"]
    static let groups = ["Hazel", "Cedar", "Birch"]
    let client = EngineClient { _ in }
    var textPolicy: Policy {
        var p = Policy()
        p.allowedTargets = ["local-text"]
        return p
    }
    struct Sample {
        let book: Int
        let evidence: String
        let expected: String
        @MainActor func score(_ body: String) -> Bool {
            let words = Set(body.lowercased().split { !$0.isLetter }.map(String.init))
            return CatalogueCheck.groups.filter { words.contains($0.lowercased()) } == [expected]
                && words.isDisjoint(with: [
                    "not", "unknown", "maybe", "cannot", "insufficient", "unclear",
                ])
        }
    }

    func trace(_ text: String) {
        FileHandle.standardError.write(Data(("ORBIT_CATALOGUE " + text + "\n").utf8))
    }

    func run(live: Bool) async throws {
        let root = URL(fileURLWithPath: "/private/tmp/orbit-catalogue-\(UUID().uuidString)")
        let files = FileManager.default
        try files.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        do {
            let first = try await client.start(.local(testDirectory: root))
            guard first.tasks.isEmpty, first.bindings.isEmpty, !first.browserConnected,
                !first.stopped
            else { throw Failure.target }
            var samples = [Sample]()
            let assigned = Self.groups.shuffled()
            for (i, book) in [1342, 11, 2701].enumerated() {
                let rows = zip(Self.authors, assigned).shuffled()
                let roster = rows.map { "\($0.0) is assigned to the \($0.1) group." }
                    .joined(separator: "\n")
                let page = try await read(book, author: Self.authors[i])
                let evidence = "[1]\n\(roster)\n\n[2]\n\(page)"
                try await verifyText(evidence)
                let sample = Sample(book: book, evidence: evidence, expected: assigned[i])
                let digest = SHA256.hash(data: Data(evidence.utf8)).prefix(6).map {
                    String(format: "%02x", $0)
                }.joined()
                trace("verified=\(book) bytes=\(evidence.utf8.count) pair=\(digest)")
                samples.append(sample)
            }
            guard samples.count == 3 else { throw Failure.evidence }
            if live {
                trace("requesting_saved_credential")
                let base = try await OrbitOpenAICheck.approvedProfile(for: Self.origin, comparison: true)
                try await compare(samples, base: base)
            }
            if OnDeviceModel.unavailable == nil {
                for sample in samples {
                    let start = ContinuousClock.now
                    do {
                        let result = try await LocalPlanner.answer(
                            request: Self.instruction, evidence: sample.evidence, maxTokens: 4096)
                        trace(
                            "apple book=\(sample.book) matched=\(sample.score(result.value)) tokens=\(result.tokens) elapsed=\(start.duration(to: .now))"
                        )
                    } catch {
                        trace("apple book=\(sample.book) unavailable")
                    }
                }
            }
        } catch {
            await client.shutdown()
            throw error
        }
        await client.shutdown()
    }

    private func verifyText(_ text: String) async throws {
        struct Check: Encodable, Sendable { let text: String; let policy: Policy }
        struct Filtered: Decodable, Sendable { let text: String; let labels: [String] }
        let checked = try await client.call(
            "check_local_text", Check(text: text, policy: textPolicy), as: Filtered.self)
        guard text == checked.text, checked.labels == ["PUBLIC"], text.utf8.count <= 3600
        else { throw Failure.evidence }
    }

    private func read(_ book: Int, author: String) async throws -> String {
        var policy = Policy()
        policy.allowedOrigins = [Self.origin]
        policy.allowedTargets = ["web"]
        var run = Start(
            goal: "Read the visible text", mode: .autonomous, target: "web",
            url: "\(Self.origin)/ebooks/\(book)", headless: true, policy: policy, readOnly: true,
            ttlSeconds: 90)
        run.maxRetries = 0
        let id = try await client.create(run)
        let deadline = ContinuousClock.now.advanced(by: .seconds(40))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            let snapshot = try await client.snapshot()
            guard snapshot.bindings.isEmpty, !snapshot.browserConnected, !snapshot.stopped,
                let task = snapshot.tasks.first(where: { $0.id == id }),
                task.target == "web", task.goal == run.goal,
                task.confirmation == nil, task.provider == "mock"
            else { throw Failure.target }
            if !task.state.isTerminal && ![.paused, .waitingForUser].contains(task.state) { continue }
            guard task.state == .completed, task.history.count == 1,
                task.history[0].hasPrefix("read · VERIFIED"),
                task.metrics["local_text_reads"]?.double == 1,
                task.metrics["screenshots_transmitted"]?.double == 0,
                task.metrics["combined_model_calls"]?.double == 0,
                task.preview?["origin"]?.string == Self.origin,
                task.preview?["source"]?.string == "playwright",
                task.preview?["image"] == nil,
                task.summary.localizedCaseInsensitiveContains(author)
            else {
                trace("read=\(book) state=\(task.state.rawValue) events=\(task.history.count)")
                throw Failure.evidence
            }
            return task.summary
        }
        throw Failure.timeout
    }
}
