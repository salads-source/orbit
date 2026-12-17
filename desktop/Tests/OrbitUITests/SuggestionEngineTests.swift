#if ORBIT_ENGINE_TEST
    import CryptoKit
    import Foundation
    import OrbitCore
    import OrbitKeychain
    import XCTest
    @testable import OrbitUI

    private actor SuggestionKeys: CredentialStore {
        private(set) var lookups = 0
        private var blocked = false
        func hold(_ enabled: Bool) { blocked = enabled }
        func get(_ account: String) async throws -> String? {
            lookups += 1
            while blocked { try await Task.sleep(for: .milliseconds(15)) }
            return "synthetic-loopback-key"
        }
        func save(_ key: String, account: String) { XCTFail("Unexpected credential change") }
        func remove(account: String?) { XCTFail("Unexpected credential removal") }
    }

    /// Deliberately private, disposable engine and HTTP endpoint. No user
    /// Keychain, foreground app, browser, live provider or Finder is involved.
    @MainActor final class SuggestionEngineTests: XCTestCase {
        private struct Sample {
            let root: URL
            let keys: SuggestionKeys
            var folder: URL { root.appending(path: "Practice") }
            var file: URL { folder.appending(path: "Rehearsal-hidden-name.txt") }

            func contacts() throws -> Int {
                try Data(contentsOf: root.appending(path: "contacts")).count
            }

            func waitFor(_ name: String) async throws -> String {
                let path = root.appending(path: name)
                for _ in 0..<250 {
                    if FileManager.default.fileExists(atPath: path.path) {
                        return try String(contentsOf: path, encoding: .ascii)
                    }
                    if FileManager.default.fileExists(atPath: root.appending(path: "failed").path) {
                        throw UserIssue("The loopback fixture rejected a request.")
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                throw UserIssue("Missing loopback fixture signal \(name)")
            }

            func checkReceipt(_ offer: SuggestionReview) async throws {
                let digest = SHA256.hash(data: Data((offer.instruction + "\0" + offer.evidence).utf8))
                    .map { String(format: "%02x", $0) }.joined()
                let received = try await waitFor("receipt")
                XCTAssertEqual(received, digest)
                XCTAssertEqual(try contacts(), 1)
            }

            func checkNoRequest() async throws {
                let count = await keys.lookups
                XCTAssertEqual(count, 0)
                XCTAssertEqual(try contacts(), 0)
            }
        }

        private func fixture(
            _ model: String, _ work: (Studio, Sample) async throws -> Void
        ) async throws {
            let fm = FileManager.default
            let root = URL(filePath: "/private/tmp/orbit-suggestions-\(UUID().uuidString)")
            let engine = root.appending(path: "Engine")
            let sample = Sample(root: root, keys: SuggestionKeys())
            let studio = Studio(
                testDirectory: engine, credentials: CredentialSession(store: sample.keys))
            let server = Process()
            func cleanup() async {
                await sample.keys.hold(false)
                await studio.shutdown()
                if server.isRunning { server.terminate() }
                for _ in 0..<100 where server.isRunning {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertFalse(server.isRunning)
                if !server.isRunning { try? fm.removeItem(at: root) }
            }
            do {
                for dir in [root, sample.folder, engine] {
                    try fm.createDirectory(
                        at: dir, withIntermediateDirectories: false,
                        attributes: [.posixPermissions: 0o700])
                }
                server.executableURL = studio.config.python
                let script = studio.config.projectRoot.appending(
                    path: "engine/tests/desktop_suggestions.py")
                server.arguments = ["-I", "-B", script.path, root.path]
                try server.run()
                let endpoint = try await sample.waitFor("ready")
                guard server.isRunning, let origin = Studio.webOrigin(endpoint),
                    origin.hasPrefix("http://127.0.0.1:"), endpoint.hasPrefix(origin + "/")
                else { throw UserIssue("Expected an isolated loopback endpoint.") }
                studio.preferences.onboarded = true
                studio.preferences.startMode = .background
                studio.preferences.localOnly = true
                studio.preferences.provider = .compatible
                studio.preferences.activeProfile.model = model
                studio.preferences.activeProfile.endpoint = endpoint
                studio.preferences.activeProfile.vision = true
                studio.preferences.activeProfile.inputUsdPerMillion = 2
                studio.preferences.activeProfile.outputUsdPerMillion = 3
                studio.preferences.maxCostUsd = 0.5
                studio.environment.foreground = {
                    XCTFail("Text suggestions cannot inspect the foreground.")
                    throw UserIssue("Unexpected foreground access")
                }
                studio.environment.installed = { _ in
                    XCTFail("A suggested destination cannot execute itself.")
                    throw UserIssue("Unexpected application lookup")
                }
                await studio.connect()
                guard studio.connection == .online else { throw UserIssue("No private engine.") }
                studio.newAgent()
                try await work(studio, sample)
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                XCTAssertFalse(fm.fileExists(atPath: root.appending(path: "failed").path))
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }

        private func wait(_ review: LocalInquiry, allowError: Bool = false) async throws {
            for _ in 0..<400 where review.busy {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(review.busy)
            if !allowError, let error = review.error { throw UserIssue(error) }
        }

        func testPlannerFirstOnUnfamiliarRequestNeverReadsForegroundOrCallsBeforeReview() async throws {
            try await fixture("outline") { studio, sample in
                XCTAssertFalse(studio.preferences.planOpenRequests)
                studio.preferences.planOpenRequests = true
                let query = "Are there any conflicts around midday tomorrow?"
                XCTAssertEqual(try CommandIntent.parse(query), .current)
                studio.draft = query
                studio.submit()
                let review = try XCTUnwrap(studio.inquiry)
                try await self.wait(review)
                let offer = try XCTUnwrap(review.pending)
                XCTAssertEqual(offer.operation, .outline)
                XCTAssertEqual(offer.instruction, query)
                XCTAssertTrue(offer.evidence.isEmpty)
                try await sample.checkNoRequest()
                studio.draft = "Different goal"
                XCTAssertNil(studio.inquiry)
                studio.approveSuggestion(review, id: offer.id)
                try await sample.checkNoRequest()
                XCTAssertFalse(studio.consultTools("Scroll down", preview: false))
                XCTAssertFalse(studio.consultTools("Open Calculator", preview: false))
            }
        }

        private func outline(_ studio: Studio, _ sample: Sample) async throws
            -> (LocalInquiry, SuggestionReview)
        {
            studio.draft =
                "Check my inbox, then visit https://museum.example.org/today and read opening hours"
            studio.submit()
            let review = try XCTUnwrap(studio.inquiry)
            try await wait(review)
            let offer = try XCTUnwrap(review.pending)
            XCTAssertEqual(review.phase, .provider)
            XCTAssertEqual(offer.operation, .outline)
            XCTAssertEqual(offer.aliases, ["destination-1.invalid": "https://museum.example.org/today"])
            XCTAssertTrue(offer.instruction.contains("destination-1.invalid"))
            XCTAssertFalse(offer.instruction.contains("museum.example.org"))
            XCTAssertFalse(offer.remote)
            XCTAssertTrue(offer.evidence.isEmpty)
            try await sample.checkNoRequest()
            return (review, offer)
        }

        private func draft(_ studio: Studio, _ sample: Sample) async throws
            -> (LocalInquiry, SuggestionReview)
        {
            try
                "The rehearsal is on Tuesday in the West Hall. Contact forest@example.invalid. Note violet-739."
                .write(to: sample.file, atomically: true, encoding: .utf8)
            studio.labels = ["PUBLIC", "PERSONAL", "CONFIDENTIAL"]
            studio.customPatterns = "violet-[0-9]+"
            studio.draft =
                "Find my rehearsal file in Downloads and draft an email confirming the day and location."
            studio.submit()
            let review = try XCTUnwrap(studio.inquiry)
            studio.searchFolder(sample.folder, review: review)
            try await wait(review)
            let match = try XCTUnwrap(review.results?.matches.first)
            studio.inspectMatch(match, in: review, read: true)
            try await wait(review)
            studio.prepareResponse(review)
            try await wait(review)
            let offer = try XCTUnwrap(review.pending)
            XCTAssertEqual(offer.operation, .draft)
            XCTAssertTrue(offer.evidence.contains("Tuesday"))
            XCTAssertTrue(offer.labels.contains("PERSONAL"))
            XCTAssertFalse(offer.evidence.contains("forest"))
            XCTAssertFalse(offer.evidence.contains("violet"))
            XCTAssertFalse(offer.evidence.contains(sample.file.lastPathComponent))
            try await sample.checkNoRequest()
            return (review, offer)
        }

        func testOnlyApprovedOutlineLeavesAndAliasesResolveLocally() async throws {
            try await fixture("outline") { studio, sample in
                let (review, offer) = try await self.outline(studio, sample)
                studio.approveSuggestion(review, id: "wrong")
                try await sample.checkNoRequest()
                studio.approveSuggestion(review, id: offer.id)
                try await self.wait(review)
                try await sample.checkReceipt(offer)
                let plan = try XCTUnwrap(review.proposal)
                XCTAssertEqual(plan.command?.steps.map(\.title), ["Mail", "museum.example.org"])
                XCTAssertEqual(review.spentCalls, 1)
                XCTAssertEqual(review.spentTokens, 20)
                XCTAssertEqual(review.budget.limits.maxSteps, studio.preferences.maxSteps - 1)
                XCTAssertEqual(review.budget.limits.maxTokens, studio.preferences.maxTokens - 20)
                XCTAssertEqual(try XCTUnwrap(review.budget.limits.maxCostUsd), 0.499952, accuracy: 1e-9)
                XCTAssertNil(review.pending)
                XCTAssertNil(studio.orderedRun)
                studio.approveSuggestion(review, id: offer.id)
                XCTAssertFalse(review.busy)
                XCTAssertEqual(try sample.contacts(), 1)
            }
        }

        func testOnlyFilteredFileEvidenceGoesToWriterAndDraftStaysInReview() async throws {
            try await fixture("draft") { studio, sample in
                let (review, offer) = try await self.draft(studio, sample)
                studio.approveSuggestion(review, id: offer.id)
                try await self.wait(review)
                try await sample.checkReceipt(offer)
                XCTAssertEqual(review.phase, .draft)
                XCTAssertEqual(review.body, "The rehearsal is on Tuesday in the West Hall.")
                XCTAssertNil(review.reviewedBody)
                XCTAssertNotNil(studio.mailBlock)
            }
        }

        func testReviewedFileAnswerUsesOneFilteredRequestWithoutMailOrExecution() async throws {
            try await fixture("answer") { studio, sample in
                try "The event is on Tuesday. Contact forest@example.invalid. Note violet-739."
                    .write(to: sample.file, atomically: true, encoding: .utf8)
                studio.labels = ["PUBLIC", "PERSONAL", "CONFIDENTIAL"]
                studio.customPatterns = "violet-[0-9]+"
                studio.draft =
                    "Find my rehearsal file in Downloads and tell me which day the event is on."
                studio.submit()
                let review = try XCTUnwrap(studio.inquiry)
                XCTAssertTrue(review.answering)
                XCTAssertEqual(review.phase, .filters)
                studio.searchFolder(sample.folder, review: review)
                try await self.wait(review)
                studio.inspectMatch(try XCTUnwrap(review.results?.matches.first), in: review, read: true)
                try await self.wait(review)
                studio.prepareResponse(review)
                try await self.wait(review)
                let offer = try XCTUnwrap(review.pending)
                XCTAssertEqual(offer.operation, .answer)
                XCTAssertTrue(offer.evidence.contains("Tuesday"))
                XCTAssertTrue(offer.labels.contains("PERSONAL"))
                XCTAssertFalse(offer.evidence.contains("forest"))
                XCTAssertFalse(offer.evidence.contains("violet"))
                XCTAssertFalse(offer.evidence.contains(sample.file.lastPathComponent))
                try await sample.checkNoRequest()
                studio.approveSuggestion(review, id: offer.id)
                try await self.wait(review)
                try await sample.checkReceipt(offer)
                XCTAssertEqual(review.phase, .answer)
                XCTAssertEqual(review.answerProvider, .compatible)
                XCTAssertEqual(review.body, "The event is on Tuesday.")
                studio.reviewMail(review)
                XCTAssertEqual(review.phase, .answer)
                XCTAssertNil(review.reviewedBody)
                studio.approveSuggestion(review, id: offer.id)
                XCTAssertEqual(try sample.contacts(), 1)
                studio.closeInquiry()
                XCTAssertTrue(review.body.isEmpty)
                XCTAssertNil(review.answerProvider)
            }
        }

        func testSelectionChangedUnderAnExistingApprovalCannotSendSourceText() async throws {
            try await fixture("draft") { studio, sample in
                let (review, offer) = try await self.draft(studio, sample)
                review.requestOnly = true
                studio.approveSuggestion(review, id: offer.id)
                try await self.wait(review, allowError: true)
                XCTAssertNotNil(review.error)
                try await sample.checkNoRequest()
            }
        }

        func testUnrequestedWebsiteIsRejectedWithoutRetryOrExecution() async throws {
            try await fixture("invalid") { studio, sample in
                let (review, offer) = try await self.outline(studio, sample)
                studio.approveSuggestion(review, id: offer.id)
                try await self.wait(review, allowError: true)
                try await sample.checkReceipt(offer)
                XCTAssertNil(review.proposal)
                XCTAssertTrue(review.unusable)
                let error = try XCTUnwrap(review.error)
                XCTAssertFalse(error.contains("unapproved.invalid"))
                studio.approveSuggestion(review, id: offer.id)
                XCTAssertFalse(review.busy)
                XCTAssertEqual(try sample.contacts(), 1)
            }
        }

        func testChangedFileBeforeApprovalNeverReachesProvider() async throws {
            try await fixture("draft") { studio, sample in
                let (review, offer) = try await self.draft(studio, sample)
                try "Human edit".write(to: sample.file, atomically: true, encoding: .utf8)
                studio.approveSuggestion(review, id: offer.id)
                try await self.wait(review, allowError: true)
                try await sample.checkNoRequest()
                XCTAssertTrue(review.body.isEmpty)
                XCTAssertNotNil(review.error)
            }
        }

        func testChangingEvidenceDuringGenerationWithholdsLateDraft() async throws {
            try await fixture("hold-draft") { studio, sample in
                let (review, offer) = try await self.draft(studio, sample)
                studio.approveSuggestion(review, id: offer.id)
                try await sample.checkReceipt(offer)
                try "Human edit".write(to: sample.file, atomically: true, encoding: .utf8)
                try Data().write(to: sample.root.appending(path: "release"), options: .atomic)
                try await self.wait(review, allowError: true)
                XCTAssertTrue(review.body.isEmpty)
                XCTAssertNil(review.reviewedBody)
                XCTAssertNotNil(review.error)
                XCTAssertTrue(review.unusable)
                XCTAssertEqual(review.spentCalls, 1)
            }
        }

        func testLockInterruptsTheSocketAndDiscardsPendingReview() async throws {
            try await fixture("hold-outline") { studio, sample in
                let (review, offer) = try await self.outline(studio, sample)
                studio.approveSuggestion(review, id: offer.id)
                try await sample.checkReceipt(offer)
                XCTAssertEqual(review.inFlight, offer.id)
                let work = review.work
                studio.lockCredentials()
                _ = try await sample.waitFor("cancelled")
                await work?.value
                XCTAssertNil(studio.inquiry)
                XCTAssertNil(review.inFlight)
                XCTAssertNil(review.proposal)
                XCTAssertEqual(try sample.contacts(), 1)
            }
        }

        func testDryRunAndChangedProfileNeverContactTheProvider() async throws {
            try await fixture("outline") { studio, sample in
                studio.mode = .dryRun
                studio.draft = "Check my inbox and draft an email"
                studio.submit()
                XCTAssertNil(studio.inquiry)
                XCTAssertNotNil(studio.routePreview)
                try await sample.checkNoRequest()
                studio.mode = .background
                let (review, offer) = try await self.outline(studio, sample)
                studio.preferences.activeProfile.endpoint += "/other"
                XCTAssertNil(studio.inquiry)
                XCTAssertNil(review.pending)
                studio.approveSuggestion(review, id: offer.id)
                XCTAssertFalse(review.busy)
                try await sample.checkNoRequest()
            }
        }

        func testExpiredCredentialReviewCannotBeApproved() async throws {
            try await fixture("outline") { studio, sample in
                let (review, offer) = try await self.outline(studio, sample)
                studio.credentials.forget()
                studio.approveSuggestion(review, id: offer.id)
                try await self.wait(review, allowError: true)
                try await sample.checkNoRequest()
                XCTAssertNil(review.proposal)
                XCTAssertNotNil(review.error)
            }
        }

        func testChangedCredentialsDuringLookupLeaveNoBlankReview() async throws {
            try await fixture("outline") { studio, sample in
                let (review, offer) = try await self.outline(studio, sample)
                await sample.keys.hold(true)
                studio.approveSuggestion(review, id: offer.id)
                for _ in 0..<150 {
                    if await sample.keys.lookups == 1 { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let count = await sample.keys.lookups
                XCTAssertEqual(count, 1)
                studio.credentials.forget()
                await sample.keys.hold(false)
                try await self.wait(review, allowError: true)
                XCTAssertEqual(try sample.contacts(), 0)
                XCTAssertNil(review.proposal)
                XCTAssertTrue(
                    studio.inquiry == nil
                        || review.error?.localizedCaseInsensitiveContains("credential") == true)
            }
        }
    }
#endif
