#if ORBIT_ENGINE_TEST
    import Foundation
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    @MainActor final class OrderedEngineTests: XCTestCase {
        private struct Site {
            let url: String
            let root: URL
            func events() throws -> String {
                try String(contentsOf: root.appending(path: "events"), encoding: .ascii)
            }
        }

        private func fixture(notices: Bool = false, _ test: (Studio, Site, Site) async throws -> Void)
            async throws
        {
            let fm = FileManager.default
            let roots = (0...2).map { _ in
                URL(fileURLWithPath: "/private/tmp/orbit-practice-\(UUID().uuidString)")
            }
            let studio = Studio(testDirectory: roots[0])
            var servers = [Process]()
            func cleanup() async {
                await studio.shutdown()
                for server in servers where server.isRunning { server.terminate() }
                for _ in 0..<100 where servers.contains(where: \.isRunning) {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertFalse(servers.contains(where: \.isRunning))
                if !servers.contains(where: \.isRunning) {
                    for root in roots { try? fm.removeItem(at: root) }
                }
            }
            do {
                for root in roots {
                    try fm.createDirectory(
                        at: root, withIntermediateDirectories: false,
                        attributes: [.posixPermissions: 0o700])
                }
                var sites = [Site]()
                for root in roots.dropFirst() {
                    let helper = studio.config.projectRoot.appending(
                        path: "engine/tests/desktop_practice.py")
                    let site = Process()
                    site.executableURL = studio.config.python
                    site.arguments =
                        ["-I", "-B", helper.path, root.path]
                        + (notices ? ["--notice", String(sites.count)] : [])
                    try site.run()
                    servers.append(site)
                    let ready = root.appending(path: "ready")
                    for _ in 0..<200 where site.isRunning && !fm.fileExists(atPath: ready.path) {
                        try await Task.sleep(for: .milliseconds(25))
                    }
                    let url = try String(contentsOf: ready, encoding: .utf8)
                    guard site.isRunning, let origin = Studio.webOrigin(url),
                        origin.hasPrefix("http://127.0.0.1:"), url.hasPrefix(origin + "/")
                    else { throw UserIssue("Expected a temporary loopback fixture.") }
                    sites.append(Site(url: url, root: root))
                }
                studio.preferences.onboarded = true
                studio.preferences.startMode = .background
                studio.preferences.sites = Set(sites.compactMap { Studio.webOrigin($0.url) })
                studio.environment.foreground = {
                    XCTFail("A named destination must not inspect the foreground.")
                    throw UserIssue("Unexpected foreground lookup")
                }
                await studio.connect()
                guard studio.connection == .online else { throw UserIssue("No private engine.") }
                studio.newAgent()
                try await test(studio, sites[0], sites[1])
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }

        private func wait(_ studio: Studio, for state: String, until ready: () -> Bool) async throws {
            for _ in 0..<440 {
                if ready() { return }
                if let problem = studio.problem { throw UserIssue(problem) }
                try await Task.sleep(for: .milliseconds(35))
            }
            throw UserIssue(
                "Timed out during \(state). \(studio.destinations?.reason ?? "") \(studio.commandAgent?.summary ?? "")"
            )
        }

        func testWebsiteFolderWebsiteDraftRevalidatesAcrossVerifiedWorkspaces() async throws {
            try await fixture { studio, first, second in
                let files = first.root.appending(path: "Reports")
                try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
                let file = files.appending(path: "findings.txt")
                // Seven consecutive digits resemble a telephone number. Keep
                // this marker textual so the source-isolation check is stable.
                let marker = "Private sample " + String((0..<9).map { _ in "abcdef".randomElement()! })
                try marker.write(to: file, atomically: true, encoding: .utf8)
                let request =
                    "Visit \(first.url) then find my findings document on this Mac, then visit \(second.url) and draft an email."
                studio.draft = request
                studio.verifyText = "Not started"
                let review = try XCTUnwrap(studio.startInquiry(request))
                let plan = try TaskOutline(
                    steps: [
                        .init(tool: .website, target: first.url, instruction: "read the heading"),
                        .init(tool: .files, target: "findings"),
                        .init(tool: .website, target: second.url, instruction: "read the heading"),
                        .init(tool: .draft),
                    ], userText: request)
                review.configure(plan)
                XCTAssertEqual(review.phase, .outline)
                XCTAssertEqual(plan.beforeSearch?.steps.count, 1)
                XCTAssertEqual(plan.command?.steps.count, 1)
                studio.runOutline(review)
                try await wait(studio, for: "folder choice") { studio.inquiry?.phase == .filters }
                let pick = try XCTUnwrap(studio.inquiry)
                XCTAssertEqual(studio.verifyText, "Not started")
                XCTAssertNil(pick.folder)
                XCTAssertNil(pick.proposal?.beforeSearch)
                XCTAssertEqual(studio.snapshot.tasks.count, 1)
                XCTAssertEqual(
                    studio.commandAgent?.preview?["origin"]?.string, Studio.webOrigin(first.url))
                studio.searchFolder(files, review: pick)
                try await wait(studio, for: "file search") { !pick.busy }
                let selected = try XCTUnwrap(pick.results?.matches.first, pick.error ?? "")
                studio.inspectMatch(selected, in: pick, read: true)
                try await wait(studio, for: "excerpt") { !pick.busy }
                XCTAssertEqual(pick.evidence?.excerpt, marker)
                let stepsBefore = pick.budget.limits.maxSteps
                pick.phase = .outline
                studio.runOutline(pick)
                XCTAssertNil(pick.folder)
                XCTAssertNil(pick.evidence)
                try await wait(studio, for: "review after second website") {
                    studio.inquiry?.phase == .excerpt && studio.inquiry?.busy == false
                }
                let writing = try XCTUnwrap(studio.inquiry)
                XCTAssertNil(writing.error)
                XCTAssertEqual(writing.evidence?.excerpt, marker)
                XCTAssertTrue(writing.body.isEmpty)
                XCTAssertNil(writing.pending)
                XCTAssertEqual(writing.sources.count, 2)
                XCTAssertTrue(writing.included.isEmpty)
                XCTAssertEqual(try studio.selectedEvidence(writing)?.excerpt, marker)
                for source in writing.sources {
                    XCTAssertNotNil(studio.reviewedResult(source))
                    writing.included.insert(source.id)
                }
                let combined = try XCTUnwrap(studio.selectedEvidence(writing))
                XCTAssertTrue(combined.excerpt.hasPrefix("[1]\n" + marker))
                XCTAssertTrue(combined.excerpt.contains("[2]\n"))
                XCTAssertTrue(combined.excerpt.contains("[3]\n"))
                XCTAssertFalse(combined.excerpt.contains(files.path))
                writing.included.removeAll()
                XCTAssertLessThan(writing.budget.limits.maxSteps, stepsBefore)
                XCTAssertEqual(studio.snapshot.tasks.count, 2)
                XCTAssertEqual(
                    studio.commandAgent?.preview?["origin"]?.string, Studio.webOrigin(second.url))
                XCTAssertTrue(
                    studio.snapshot.tasks.allSatisfy {
                        $0.state == .completed && $0.goal == "read the heading"
                            && !$0.history.joined().contains(marker) && !$0.summary.contains(marker)
                    })
                try "A human change".write(to: file, atomically: true, encoding: .utf8)
                studio.prepareResponse(writing)
                try await wait(studio, for: "changed file veto") { !writing.busy }
                XCTAssertNotNil(writing.error)
                XCTAssertTrue(writing.body.isEmpty)
                XCTAssertNil(writing.pending)
                XCTAssertEqual(try first.events(), "")
                XCTAssertEqual(try second.events(), "")
            }
        }

        func testWebResultsRequireExplicitSelectionAndRemovalForgetsTheReview() async throws {
            try await fixture { studio, first, second in
                let request = "Compare \(first.url) and \(second.url) and draft an email."
                let review = try XCTUnwrap(studio.startInquiry(request))
                review.configure(
                    try TaskOutline(
                        steps: [
                            .init(tool: .website, target: first.url, instruction: "read the heading"),
                            .init(tool: .website, target: second.url, instruction: "read the heading"),
                            .init(tool: .draft),
                        ], userText: request))
                studio.runOutline(review)
                try await wait(studio, for: "source selection") { studio.inquiry?.phase == .excerpt }
                let writing = try XCTUnwrap(studio.inquiry)
                XCTAssertEqual(writing.sources.count, 2)
                XCTAssertTrue(writing.included.isEmpty)
                XCTAssertThrowsError(try studio.selectedEvidence(writing))
                writing.requestOnly = true
                XCTAssertNil(try studio.selectedEvidence(writing))
                writing.requestOnly = false
                let source = try XCTUnwrap(writing.sources.first)
                let original = try XCTUnwrap(studio.reviewedResult(source))
                writing.included.insert(source.id)
                XCTAssertEqual(try studio.selectedEvidence(writing)?.excerpt, original.summary)
                studio.apply(.init(tasks: studio.snapshot.tasks.filter { $0.id != source.id }))
                XCTAssertNil(studio.inquiry)
                XCTAssertTrue(writing.sources.isEmpty)
                XCTAssertTrue(writing.included.isEmpty)
                XCTAssertFalse(writing.current(studio))
                XCTAssertEqual(try first.events(), "")
                XCTAssertEqual(try second.events(), "")
            }
        }

        func testTwoSiteAnswerRequiresNewEvidenceSelectionAndRejectsRequestOnly() async throws {
            try await fixture { studio, first, second in
                // No provider key, model identifier or live configuration.
                // Merely selecting a cloud provider must not send either page.
                studio.preferences.provider = .openai
                studio.preferences.localOnly = false
                studio.draft = "Compare the headings on \(first.url) and \(second.url)"
                studio.submit()
                let review = try XCTUnwrap(studio.inquiry)
                XCTAssertEqual(review.phase, .outline)
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                studio.runOutline(review)
                try await self.wait(studio, for: "answer sources") { studio.inquiry?.phase == .excerpt }
                let answer = try XCTUnwrap(studio.inquiry)
                XCTAssertEqual(answer.spentCalls, 0)
                XCTAssertNil(studio.pendingRemote)
                XCTAssertTrue(studio.snapshot.tasks.allSatisfy { $0.isLocalExcerpt })
                XCTAssertTrue(answer.answering)
                XCTAssertEqual(answer.sources.count, 2)
                XCTAssertEqual(studio.destinations?.reviewStatus, .sources)
                XCTAssertThrowsError(try studio.selectedEvidence(answer))
                answer.requestOnly = true
                XCTAssertThrowsError(try studio.selectedEvidence(answer))
                answer.requestOnly = false
                let firstTask = try XCTUnwrap(studio.reviewedResult(answer.sources[0]))
                let secondTask = try XCTUnwrap(studio.reviewedResult(answer.sources[1]))
                XCTAssertNotEqual(firstTask.id, secondTask.id)
                answer.included = [secondTask.id]
                XCTAssertEqual(try studio.selectedEvidence(answer)?.excerpt, secondTask.summary)
                answer.included.insert(firstTask.id)
                XCTAssertEqual(
                    try studio.selectedEvidence(answer)?.excerpt,
                    "[1]\n\(firstTask.summary)\n\n[2]\n\(secondTask.summary)")
                try answer.showResponse("A synthetic answer", provider: .mock)
                XCTAssertEqual(studio.destinations?.reviewStatus, .answered)
                XCTAssertEqual(answer.phase, .answer)
                studio.apply(.init(tasks: [secondTask]))
                XCTAssertNil(studio.inquiry)
                XCTAssertTrue(answer.body.isEmpty)
                XCTAssertEqual(try first.events(), "")
                XCTAssertEqual(try second.events(), "")
            }
        }

        func testVoiceClickThenAppThenAnotherWebsiteRequiresVerifiedFreshTasks() async throws {
            try await fixture { studio, first, second in
                var installed = [String]()
                studio.environment.installed = { name in
                    installed.append(name)
                    XCTAssertEqual(try first.events(), "start\n")
                    return CommandApp(
                        name: "Fixture", bundle: "org.orbit.synthetic",
                        url: first.root.appending(path: "Fixture.app"), pid: 42)
                }
                studio.environment.focusedWindow = { _, _ in
                    XCTFail("An already-open app requires no window read.")
                    throw UserIssue("Unexpected window lookup")
                }
                let request =
                    "Open \(first.url) and click Start practice, then open Fixture, then open \(second.url) and read the heading"
                studio.verifyText = "Not started"
                studio.testTranscript(request, final: false)
                XCTAssertNil(studio.destinations)
                studio.testTranscript(request, final: true)
                try await wait(studio, for: "first review") { studio.commandAgent?.confirmation != nil }
                let id = try XCTUnwrap(studio.activeCommand)
                let task = try XCTUnwrap(studio.commandAgent)
                guard let proposal = task.confirmation, proposal.verb.rawValue == "click",
                    proposal.description.contains("“Start practice”"),
                    task.goal == "click Start practice",
                    task.preview?["origin"]?.string == Studio.webOrigin(first.url)
                else { throw UserIssue("Unexpected first action") }
                XCTAssertEqual(studio.destinations?.index, 0)
                XCTAssertEqual(studio.snapshot.tasks.count, 1)
                XCTAssertTrue(installed.isEmpty)
                XCTAssertEqual(try first.events(), "")
                studio.foregroundChanged()
                studio.decide(task, allow: true)
                try await wait(studio, for: "all destinations") { studio.orderedRun == nil }
                let batch = try XCTUnwrap(studio.destinations)
                XCTAssertEqual(batch.phase, .completed, batch.reason ?? "")
                XCTAssertTrue(batch.entries.allSatisfy(\.verified))
                XCTAssertEqual(installed, ["Fixture"])
                XCTAssertEqual(try first.events(), "start\n")
                XCTAssertEqual(try second.events(), "")
                XCTAssertEqual(studio.snapshot.tasks.count, 2)
                XCTAssertTrue(
                    studio.snapshot.tasks.allSatisfy {
                        $0.state == .completed && $0.awaitingInstruction != true
                    })
                let final = try XCTUnwrap(studio.commandAgent)
                XCTAssertNotEqual(final.id, id)
                XCTAssertEqual(final.goal, "read the heading")
                XCTAssertEqual(final.preview?["origin"]?.string, Studio.webOrigin(second.url))
                XCTAssertTrue(final.history.first?.hasPrefix("read · VERIFIED") == true)
                XCTAssertFalse(final.history.joined().contains("Your turn"))
                XCTAssertFalse(final.history.joined().contains("click · VERIFIED"))
                XCTAssertEqual(final.metrics["llm_calls"]?.double, 0)
                XCTAssertEqual(batch.budget.limits.maxSteps, studio.preferences.maxSteps - 5)
                XCTAssertNil(studio.readyWorkspace)
            }
        }

        func testOpenOnlyIsClosedBeforeNextWebsiteAndPauseAllowsVoiceCancellation() async throws {
            try await fixture { studio, first, second in
                studio.draft =
                    "Open \(first.url), then open \(second.url) and click Start practice, then open Fixture"
                studio.environment.installed = { _ in
                    XCTFail("Ran after cancellation"); throw UserIssue("Stopped")
                }
                studio.submit()
                try await wait(studio, for: "second review") { studio.commandAgent?.confirmation != nil }
                let firstID = try XCTUnwrap(studio.orderedRun?.entries.first?.taskID)
                XCTAssertEqual(
                    studio.snapshot.tasks.first(where: { $0.id == firstID })?.state, .completed)
                let current = try XCTUnwrap(studio.commandAgent)
                XCTAssertEqual(current.preview?["origin"]?.string, Studio.webOrigin(second.url))
                studio.control(.pause, current.id)
                try await wait(studio, for: "pause") { studio.orderedRun?.phase == .paused }
                XCTAssertEqual(studio.orderedRun?.index, 1)
                studio.testTranscript("Cancel", final: true)
                try await wait(studio, for: "cancel") { studio.commandAgent?.state == .cancelled }
                XCTAssertEqual(studio.destinations?.phase, .stopped)
                XCTAssertEqual(try first.events(), "")
                XCTAssertEqual(try second.events(), "")
            }
        }

        func testClarificationAndPermissionWithdrawalCannotStartNextSite() async throws {
            try await fixture { studio, first, second in
                studio.draft = "Open \(first.url) and click Missing control, then open \(second.url)"
                studio.submit()
                try await wait(studio, for: "clarification") { studio.orderedRun == nil }
                XCTAssertEqual(studio.destinations?.phase, .stopped)
                XCTAssertEqual(studio.snapshot.tasks.count, 1)
                XCTAssertEqual(studio.commandAgent?.state, .waitingForUser)
                XCTAssertNil(studio.commandAgent?.confirmation)
                studio.newAgent()
                studio.draft = "Open \(first.url) and click Start practice, then open \(second.url)"
                studio.submit()
                try await wait(studio, for: "pending approval") {
                    studio.commandAgent?.confirmation != nil
                }
                let pending = try XCTUnwrap(studio.commandAgent)
                studio.preferences.readOnly = true
                XCTAssertNil(studio.orderedRun)
                try await wait(studio, for: "withdrawn action") {
                    studio.commandAgent?.state == .cancelled
                }
                studio.decide(pending, allow: true)
                XCTAssertEqual(try first.events(), "")
                XCTAssertEqual(try second.events(), "")
                XCTAssertEqual(studio.snapshot.tasks.count, 2)
            }
        }

        #if ORBIT_APPLE_MODEL_TEST
            func testAutomaticComparisonOfTwoIndependentNotices() async throws {
                if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
                try await fixture(notices: true) { studio, first, second in
                    studio.preferences.provider = .apple
                    studio.draft =
                        "Compare the meeting notices on \(first.url) and \(second.url) and tell me both room names."
                    studio.submit()
                    let proposal = try XCTUnwrap(studio.inquiry)
                    try await self.wait(studio, for: "local proposal") { !proposal.busy }
                    XCTAssertNil(proposal.error)
                    XCTAssertTrue(proposal.answering)
                    let sequence = try XCTUnwrap(proposal.proposal?.command)
                    XCTAssertEqual(
                        sequence.steps.compactMap(\.instruction),
                        Array(repeating: "Read the visible text", count: 2))
                    XCTAssertEqual(proposal.spentCalls, 0)
                    XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                    studio.runOutline(proposal)
                    try await self.wait(studio, for: "two read results") {
                        studio.inquiry?.phase == .excerpt
                    }
                    let review = try XCTUnwrap(studio.inquiry)
                    guard review.answering, review.sources.count == 2 else {
                        throw UserIssue("Missing source selection.")
                    }
                    XCTAssertTrue(review.included.isEmpty)
                    let sourceTasks = review.sources.compactMap { studio.reviewedResult($0) }
                    XCTAssertEqual(sourceTasks.count, 2)
                    XCTAssertTrue(
                        sourceTasks.allSatisfy {
                            $0.isLocalExcerpt && $0.metrics["llm_calls"]?.double == 0
                        })
                    XCTAssertEqual(Set(sourceTasks.map(\.id)).count, 2)
                    XCTAssertTrue(
                        sourceTasks.allSatisfy {
                            $0.history.allSatisfy { $0.hasPrefix("read · VERIFIED") }
                        })
                    review.included = Set(sourceTasks.map(\.id))
                    studio.prepareResponse(review)
                    try await self.wait(studio, for: "local answer") { !review.busy }
                    XCTAssertEqual(review.phase, .answer, review.error ?? "")
                    XCTAssertEqual(review.spentCalls, 1)
                    XCTAssertNil(review.reviewedBody)
                    for site in [first, second] {
                        let expected = try String(
                            contentsOf: site.root.appending(path: "oracle"), encoding: .utf8
                        )
                        .replacingOccurrences(of: "Room ", with: "")
                        XCTAssertTrue(
                            review.body.localizedCaseInsensitiveContains(expected),
                            "Expected \(expected) in \(review.body)")
                        XCTAssertEqual(try site.events(), "")
                    }
                }
            }
        #endif

        func testLiveNamedSiteDoesNotReceiveTheLaterAppOrWebsiteInstruction() async throws {
            try await fixture { studio, first, second in
                var resolved = [String]()
                studio.environment.installed = { name in
                    resolved.append(name)
                    XCTAssertEqual(try first.events(), "start\n")
                    return CommandApp(
                        name: "Fixture", bundle: "org.orbit.synthetic",
                        url: first.root.appending(path: "Fixture.app"), pid: 42)
                }
                studio.live.start(studio, listen: false, window: false, lookup: false)
                defer { studio.live.stop(studio) }
                let original = try XCTUnwrap(studio.live.id)
                studio.draft =
                    "Okay, can we open the website \(first.url) and click Start practice, then open Fixture, then visit \(second.url) and read the heading"
                studio.submit()
                try await wait(studio, for: "first Live review") {
                    studio.commandAgent?.confirmation != nil
                        || (!studio.launching && studio.destinations == nil)
                }
                let batch = try XCTUnwrap(studio.orderedRun, studio.problem ?? "No ordered run")
                XCTAssertEqual(batch.entries.count, 3)
                let firstTask = try XCTUnwrap(studio.commandAgent)
                XCTAssertTrue(studio.live.owns(firstTask.id))
                XCTAssertEqual(firstTask.goal, "click Start practice")
                XCTAssertEqual(firstTask.preview?["origin"]?.string, Studio.webOrigin(first.url))
                XCTAssertTrue(resolved.isEmpty)
                XCTAssertEqual(try first.events(), "")
                XCTAssertEqual(try second.events(), "")
                studio.decide(firstTask, allow: true)
                try await wait(studio, for: "Live handoff") { studio.orderedRun == nil }
                XCTAssertEqual(batch.phase, .completed, batch.reason ?? "")
                XCTAssertEqual(resolved, ["Fixture"])
                XCTAssertEqual(studio.live.id, original)
                XCTAssertEqual(try first.events(), "start\n")
                XCTAssertEqual(try second.events(), "")
                let last = try XCTUnwrap(studio.commandAgent)
                XCTAssertNotEqual(firstTask.id, last.id)
                XCTAssertEqual(last.goal, "read the heading")
                XCTAssertTrue(studio.live.owns(last.id))
                XCTAssertEqual(last.preview?["origin"]?.string, Studio.webOrigin(second.url))
                XCTAssertEqual(last.state, .completed)
            }
        }

        func testBudgetAndDeclinedReviewPreventAdditionalDestination() async throws {
            try await fixture { studio, first, second in
                studio.preferences.maxSteps = 2
                studio.draft =
                    "Open \(first.url) and read the heading, then open \(second.url) and click Start practice"
                studio.submit()
                try await wait(studio, for: "budget stop") {
                    studio.orderedRun == nil && !studio.launching
                }
                XCTAssertEqual(studio.destinations?.phase, .stopped)
                XCTAssertEqual(studio.snapshot.tasks.count, 1)
                XCTAssertEqual(studio.snapshot.tasks.first?.state, .completed)
                XCTAssertTrue(studio.problem?.contains("limit") == true)
                studio.preferences.maxSteps = 12
                studio.newAgent()
                studio.draft =
                    "Open \(first.url) and click Start practice, then open \(second.url) and click Start practice"
                studio.submit()
                try await wait(studio, for: "declined review") {
                    studio.commandAgent?.confirmation != nil
                }
                studio.decide(try XCTUnwrap(studio.commandAgent), allow: false)
                try await wait(studio, for: "decline") {
                    studio.commandAgent?.state == .paused || studio.commandAgent?.state == .cancelled
                }
                XCTAssertEqual(studio.destinations?.phase, .stopped)
                XCTAssertEqual(studio.snapshot.tasks.count, 2)
                XCTAssertEqual(try first.events(), "")
                XCTAssertEqual(try second.events(), "")
            }
        }
    }
#endif
