import CryptoKit
import Foundation
import OrbitCore

extension Agent {
    var isLocalExcerpt: Bool {
        state == .completed && goal == "Read the visible text"
            && metrics["local_text_reads"]?.double == 1
    }

    var partialExcerpt: Bool {
        isLocalExcerpt && metrics["excerpt_truncated"]?.double == 1
    }
}

/// A local reference to a read from this command, never an instruction, grant
/// or copy of its contents. A changed or forgotten result is no longer usable.
struct DraftSource: Identifiable {
    let id: String
    let title: String
    private let digest: SHA256.Digest?

    init(id: String, title: String, task: Agent?) {
        self.id = id
        self.title = title
        digest = task.map(Self.digest)
    }

    private static func digest(_ task: Agent) -> SHA256.Digest {
        let properties =
            [
                task.id, task.target, String(task.updatedAt), task.summary,
                task.preview?["observation_id"]?.string ?? "",
            ] + (task.labels ?? []).sorted()
        // Length-delimited fields keep arbitrary Unicode and separators unambiguous.
        var hash = SHA256()
        for field in properties {
            withUnsafeBytes(of: UInt64(field.utf8.count).bigEndian) {
                hash.update(bufferPointer: $0)
            }
            hash.update(data: Data(field.utf8))
        }
        return hash.finalize()
    }

    func matches(_ task: Agent) -> Bool {
        task.id == id && digest == Self.digest(task)
    }
}

@MainActor extension Studio {
    func reviewedResult(_ source: DraftSource) -> Agent? {
        guard let task = eligibleResult(source.id), source.matches(task),
            let categories = task.labels, Set(categories).isSubset(of: labels)
        else { return nil }
        return task
    }

    func sources(in run: DestinationRun) -> [DraftSource] {
        run.entries.compactMap { entry in
            guard let id = entry.taskID, entry.verified else { return nil }
            return DraftSource(id: id, title: entry.title, task: eligibleResult(id))
        }
    }

    func selectedEvidence(_ review: LocalInquiry) throws -> FilteredExcerpt? {
        if let source = review.directSource {
            guard let task = reviewedResult(source), let detail = review.evidence,
                task.summary == detail.excerpt, Set(task.labels ?? []) == Set(detail.labels)
            else { throw UserIssue("The result changed. Review the source again.") }
        }
        let chosen = review.sources.filter { review.included.contains($0.id) }
        var pieces = [String]()
        var categories = Set<String>()
        var partial = false
        if let detail = review.evidence {
            pieces.append(detail.excerpt)
            partial = detail.truncated
            categories.formUnion(detail.labels)
        }
        if !review.extraFiles.isEmpty {
            guard let primary = review.selection, review.evidence != nil, review.folder != nil,
                review.directSource == nil, !review.requestOnly, review.extraFiles.count <= 3,
                Set(review.extraFiles.map(\.id) + [primary.stamp]).count == review.extraFiles.count + 1
            else { throw UserIssue("Choose each file once from this folder.") }
            for file in review.extraFiles {
                pieces.append(file.detail.excerpt)
                categories.formUnion(file.detail.labels)
                partial = partial || file.detail.truncated
            }
        }
        guard chosen.count == review.included.count else {
            throw UserIssue("A result was removed. Check the selected sources.")
        }
        for reference in chosen {
            guard let task = reviewedResult(reference), let scope = task.labels else {
                throw UserIssue("A result changed. Review the sources again.")
            }
            pieces.append(task.summary)
            categories.formUnion(scope)
            partial = partial || task.partialExcerpt
        }
        if review.answering {
            guard !review.requestOnly,
                pieces.contains(where: {
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                })
            else {
                throw UserIssue("Select at least one verified source for the answer.")
            }
        }
        if pieces.isEmpty {
            guard review.sources.isEmpty || review.requestOnly else {
                throw UserIssue("Choose the results to include or use only the original request.")
            }
            return nil
        }
        let content =
            pieces.count == 1
            ? pieces[0]
            : pieces.enumerated().map { "[\($0.offset + 1)]\n\($0.element)" }.joined(separator: "\n\n")
        guard !content.isEmpty, content.unicodeScalars.count <= 4096 else {
            throw UserIssue(
                "Use fewer sources. The selected text can have up to 4,096 characters.")
        }
        return FilteredExcerpt(excerpt: content, truncated: partial, labels: categories.sorted())
    }
}
