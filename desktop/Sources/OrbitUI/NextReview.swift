import CryptoKit
import Foundation
import OrbitCore

/// A user's choice to continue this one reviewed command. No file contents
/// or earlier model response are included in any intermediate app command.
struct NextReview {
    struct Reference {
        let folder: URL
        let result: FileMatch
        let digest: SHA256.Digest
    }
    enum Operation {
        case chooseFolder(TaskOutline)
        case compose(Reference?)
    }
    let operation: Operation
    private var additionalReferences = [Reference]()
    let request: String
    let session: UUID
    let planner: ProviderKind
    let labels: Set<String>
    let calls: Int
    let tokens: Int
    let sources: [DraftSource]
    let requestsText: Bool
    let answering: Bool
    var laterCheck: String?
    var laterEarlyFinish = false

    @MainActor init?(_ review: LocalInquiry, plan: TaskOutline) {
        if plan.beforeSearch != nil, let rest = plan.remainingSearch() {
            operation = .chooseFolder(rest)
        } else if plan.compose || plan.answer {
            if let match = review.selection {
                guard let folder = review.folder, let detail = review.evidence,
                    review.results?.matches.contains(match) == true
                else { return nil }
                operation = .compose(
                    .init(
                        folder: folder, result: match,
                        digest: SHA256.hash(data: Data(detail.excerpt.utf8))))
                for item in review.extraFiles {
                    guard review.results?.matches.contains(item.match) == true else { return nil }
                    additionalReferences.append(
                        Reference(
                            folder: folder, result: item.match,
                            digest: SHA256.hash(data: Data(item.detail.excerpt.utf8))))
                }
            } else {
                operation = .compose(nil)
            }
        } else {
            return nil
        }
        request = review.request
        session = review.session
        planner = review.planner
        labels = review.dataLabels
        calls = review.spentCalls
        tokens = review.spentTokens
        sources = review.sources
        requestsText = plan.compose || plan.answer
        answering = plan.answer
    }

    var otherFiles: [Reference] { additionalReferences }
}

extension Studio {
    /// Reacquire the permitted source after intervening work. If another
    /// command was started or dismissed, never restore a stale grant.
    func presentNextReview(_ next: NextReview, after batch: DestinationRun) {
        guard next.session == commandSession, draft.isEmpty, inquiry == nil,
            destinations === batch, batch.phase == .completed,
            let review = startInquiry(next.request, continuing: true, budget: batch.budget)
        else {
            batch.reviewStatus = .cleared
            batch.reason = "The previous command bar closed. No further data was read."
            return
        }
        review.precedingRun = batch
        review.planner = next.planner
        review.spentCalls = next.calls
        review.spentTokens = next.tokens
        review.dataLabels.formUnion(next.labels)
        review.answering = next.answering
        if next.requestsText {
            review.sources = next.sources + sources(in: batch)
        }
        do {
            _ = try review.budget.remainingSeconds()
        } catch {
            review.error = "No time or budget remains for the next step. Start a new command."
            review.unusable = true
            return
        }
        switch next.operation {
        case .chooseFolder(let rest):
            if let check = next.laterCheck {
                guard verifyText.isEmpty || verifyText == check else {
                    review.error = "The required result changed. Review the remaining steps again."
                    return
                }
                verifyText = check
                finishOnMatch = next.laterEarlyFinish
            }
            review.configure(rest)
        case .compose(let reference):
            if let reference {
                review.folder = reference.folder
                review.selection = reference.result
                review.phase = .excerpt
                performLocal(review) { [self] in
                    var verified = [ReviewedFile]()
                    for item in next.otherFiles {
                        try review.budget.consumeLocalStep()
                        let source = try await inspectReference(
                            folder: item.folder, match: item.result, read: true, in: review)
                        guard SHA256.hash(data: Data(source.excerpt.utf8)) == item.digest else {
                            throw UserIssue("A selected file changed. Review the sources again.")
                        }
                        verified.append(ReviewedFile(match: item.result, detail: source))
                    }
                    let detail = try await fileDetails(reference.result, in: review, read: true)
                    guard SHA256.hash(data: Data(detail.excerpt.utf8)) == reference.digest else {
                        throw UserIssue("The selected text changed. Search for the file again.")
                    }
                    review.evidence = detail
                    review.extraFiles = verified
                    for item in verified { review.dataLabels.formUnion(item.detail.labels) }
                    review.dataLabels.formUnion(detail.labels)
                }
            } else if !review.sources.isEmpty {
                review.phase = .excerpt
            } else if next.answering {
                review.unusable = true
                review.phase = .excerpt
                review.error =
                    "There isn’t any verified text to answer from. Request a read of the source first."
            } else {
                do {
                    review.configure(
                        try TaskOutline(steps: [.init(tool: .draft)], userText: next.request))
                } catch { review.error = "Start a fresh draft with your instruction." }
            }
        }
    }
}
