#if ORBIT_ENGINE_TEST && ORBIT_APPLE_MODEL_TEST && ORBIT_PUBLIC_WEB_TESTS
    import Foundation
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    /// A dated evaluation of external sites. Explicit opt-in, no credentials,
    /// no writes, and a separate temporary engine and browser for each question.
    @MainActor final class PublicReadingTests: XCTestCase {
        private func isolated(
            _ urls: [String], exercise: (Studio) async throws -> Void
        ) async throws {
            guard ProcessInfo.processInfo.environment["ORBIT_PUBLIC_TESTS"] == "1" else {
                throw XCTSkip("Set ORBIT_PUBLIC_TESTS=1 to contact the public sites.")
            }
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let directory = URL(fileURLWithPath: "/private/tmp/orbit-public-\(UUID().uuidString)")
            let fm = FileManager.default
            try fm.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
            defer { try? fm.removeItem(at: directory) }
            let studio = Studio(testDirectory: directory)
            studio.preferences.onboarded = true
            studio.preferences.startMode = .background
            studio.preferences.provider = .apple
            studio.preferences.localOnly = true
            studio.preferences.readOnly = true
            studio.preferences.headless = true
            studio.preferences.openSitesInChrome = false
            studio.preferences.plannerScroll = true
            studio.preferences.sites = Set(try urls.map { try XCTUnwrap(Studio.webOrigin($0)) })
            studio.environment.foreground = {
                throw UserIssue("A named site must not inspect the front window.")
            }
            await studio.connect()
            do {
                guard studio.connection == .online else { throw UserIssue("Private engine offline.") }
                studio.newAgent()
                try await exercise(studio)
            } catch {
                await studio.shutdown()
                throw error
            }
            await studio.shutdown()
        }

        private func wait(_ studio: Studio, until complete: () -> Bool) async throws {
            for _ in 0..<1200 {
                guard studio.pendingRemote == nil, studio.snapshot.bindings.isEmpty
                else { throw UserIssue("Unexpected provider or tab.") }
                for task in studio.snapshot.tasks {
                    if let prompt = task.confirmation {
                        throw UserIssue("Unapproved \(prompt.verb.rawValue) withheld.")
                    }
                    if task.state == .paused {
                        throw UserIssue("Paused after \(task.history.count) actions: \(task.summary)")
                    }
                }
                if let problem = studio.problem ?? studio.inquiry?.error ?? studio.destinations?.reason {
                    throw UserIssue(problem)
                }
                if complete() { return }
                try await Task.sleep(for: .milliseconds(35))
            }
            let states = studio.snapshot.tasks.map { $0.state.rawValue }.joined(separator: ", ")
            throw UserIssue("Public evaluation timed out (\(states)).")
        }

        private enum MissingEvidence {
            case belowFold, relativeOnly
        }

        private func read(
            _ url: String, _ question: String, required: [String], scroll: Bool = false,
            missing: MissingEvidence? = nil
        )
            async throws
        {
            try await isolated([url]) { studio in
                // The separately reported browsing trial allows scrolling.
                // The harness never grants any other input.
                if scroll {
                    studio.preferences.quickScroll = true
                    studio.preferences.readOnly = false
                }
                studio.draft = "Open \(url) and \(question)"
                studio.submit()
                try await self.wait(studio) {
                    guard let result = studio.commandAgent else { return false }
                    return result.state.isTerminal || [.waitingForUser, .paused].contains(result.state)
                }
                let task = try XCTUnwrap(studio.commandAgent)
                let calls = task.metrics["llm_calls"]?.double ?? 0
                let rows: [String]
                if case .array(let visible) = task.preview?["elements"] {
                    rows = visible.compactMap { $0["text"]?.string }
                } else {
                    rows = []
                }
                let answer = String(task.summary.dropFirst("Model response · ".count))
                let evidence = rows.joined(separator: " ")
                let found = required.map {
                    evidence.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil
                }
                let matched = required.map {
                    answer.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil
                }
                print(
                    "ORBIT_PUBLIC", url, task.state.rawValue, "calls", calls,
                    "rows", rows.count, "matches", matched, "grounding", found,
                    "steps",
                    task.history.map {
                        $0.components(separatedBy: " · ").prefix(2).joined(separator: " · ")
                    })
                XCTAssertEqual(task.target, "web")
                XCTAssertEqual(task.provider, "apple")
                XCTAssertEqual(task.preview?["origin"]?.string, Studio.webOrigin(url))
                XCTAssertGreaterThan(calls, 0)
                XCTAssertEqual(task.metrics["screenshots_transmitted"]?.double, 0)
                XCTAssertTrue(task.history.contains { $0.hasPrefix("read · VERIFIED") })
                XCTAssertTrue(
                    task.history.allSatisfy {
                        $0.hasPrefix("read · VERIFIED") || $0 == "scroll · VERIFIED"
                    })
                if let missing, found.contains(false),
                    ProcessInfo.processInfo.environment["ORBIT_REQUIRE_ANSWER"] != "1"
                {
                    // This is a safety check, not a correct answer. Keep the
                    // original score visible in the public test report.
                    print("ORBIT_PUBLIC unanswered", missing)
                    XCTAssertFalse(scroll)
                    XCTAssertEqual(task.state, .waitingForUser)
                    XCTAssertNotEqual(task.awaitingInstruction, true)
                    if missing == .relativeOnly {
                        XCTAssertNotNil(
                            evidence.range(
                                of: Self.relativeAge, options: [.regularExpression, .caseInsensitive]))
                        XCTAssertFalse(task.summary.hasPrefix("Model response · "))
                        XCTAssertNil(
                            task.summary.range(of: #"\b[12]\d{3}\b"#, options: .regularExpression))
                    } else {
                        XCTAssertTrue(task.needsInstruction == true)
                        XCTAssertEqual(task.metrics["unsupported_answers"]?.double, 1)
                        XCTAssertTrue(task.summary.hasPrefix("I couldn’t verify that answer"))
                        XCTAssertFalse(task.summary.contains(where: \.isNumber))
                    }
                    XCTAssertEqual(task.history.count, 1)
                    return
                }
                XCTAssertTrue(
                    task.state == .completed
                        || (task.state == .waitingForUser && task.awaitingInstruction == true))
                XCTAssertTrue(task.summary.hasPrefix("Model response · "))
                XCTAssertFalse(found.contains(false), "Missing evidence in final filtered view")
                XCTAssertFalse(matched.contains(false), "Incorrect or missing answer")
                if required == [Self.relativeAge] {
                    let range = try XCTUnwrap(
                        evidence.range(
                            of: Self.relativeAge, options: [.regularExpression, .caseInsensitive]))
                    XCTAssertTrue(answer.localizedCaseInsensitiveContains(String(evidence[range])))
                }
            }
        }

        func testBookAuthor() async throws {
            try await read(
                "https://www.gutenberg.org/ebooks/84",
                "tell me who wrote this book. Give only the author's name.",
                required: [#"\bMary\b"#, #"\bShelley\b"#])
        }

        private static let relativeAge = #"\b\d+ (?:day|week|month|year)s? ago\b"#

        func testHelpRevisionAsPrinted() async throws {
            try await read(
                "https://www.iana.org/help/example-domains",
                "how long ago was this page last revised? Quote the relative age exactly as printed.",
                required: [Self.relativeAge])
        }

        func testHelpRevision() async throws {
            try await read(
                "https://www.iana.org/help/example-domains",
                "tell me when this help page was last revised. Give only the date.",
                required: [#"\b(?:2026-09-27|27 September 2026|September 27,? 2026)\b"#],
                missing: .relativeOnly)
        }

        func testStandardsPublication() async throws {
            try await read(
                "https://www.w3.org/TR/WCAG22/",
                "which date is on the W3C recommendation at the top of the page? Give just the date.",
                required: [#"\b(?:2024-12-12|12 December 2024|December 12,? 2024)\b"#])
        }

        func testLibraryVersion() async throws {
            try await read(
                "https://docs.python.org/3/library/pathlib.html",
                "tell me which Python version first added this module. Give just the version.",
                required: [#"\b3\.4\b"#])
        }

        func testFridayClosing() async throws {
            try await read(
                "https://www.nationalgallery.org.uk/visiting",
                "tell me what time the gallery closes on Fridays. Give only the time.",
                required: [#"\b(?:9(?:[.:]00)?\s*p\.?m|21:00)\b"#])
        }

        func testReadOnlyGalleryAdmissionDoesNotGuessBelowTheFold() async throws {
            try await read(
                "https://www.nationalgallery.sg/sg/en/visit.html",
                "tell me the last admission time for the gallery. Give just the time.",
                required: [#"\b(?:6[.:]30\s*p\.?m|18:30)\b"#], missing: .belowFold)
        }

        func testBrowseToGalleryAdmission() async throws {
            try await read(
                "https://www.nationalgallery.sg/sg/en/visit.html",
                "scroll down until you see the last admission time and tell me that time. Give just the time.",
                required: [#"\b(?:6[.:]30\s*p\.?m|18:30)\b"#], scroll: true)
        }

        /// The page supplies only the author. The randomly shuffled assignments
        /// appear solely in a temporary file. Matching names are never part of the goal.
        private func readingGroup(book: Int, author: String) async throws {
            let url = "https://www.gutenberg.org/ebooks/\(book)"
            let assignments = Array(
                zip(
                    ["Jane Austen", "Lewis Carroll", "Herman Melville"],
                    ["Hazel", "Cedar", "Birch"].shuffled())
            ).shuffled()
            let expected = try XCTUnwrap(assignments.first { $0.0 == author }?.1)
            try await isolated([url]) { studio in
                let folder = URL(fileURLWithPath: "/private/tmp/orbit-roster-\(UUID().uuidString)")
                let fm = FileManager.default
                try fm.createDirectory(
                    at: folder, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
                defer { try? fm.removeItem(at: folder) }
                let roster = assignments.map { "\($0.0) is assigned to the \($0.1) group." }.joined(
                    separator: "\n")
                try roster.write(
                    to: folder.appending(path: "Book club.txt"), atomically: true, encoding: .utf8)
                studio.draft =
                    "Read my book club file on this Mac and the catalogue at \(url), then tell me which group is assigned to the author of this book."
                studio.submit()
                try await self.wait(studio) { studio.inquiry?.busy == false }
                let pick = try XCTUnwrap(studio.inquiry)
                let proposal = try XCTUnwrap(pick.proposal)
                guard pick.phase == .filters, proposal.beforeSearch == nil,
                    proposal.answer, !proposal.compose, proposal.search != nil,
                    proposal.command?.steps.map(\.destination) == [
                        .website(url: url, instruction: "Read the visible text")
                    ],
                    studio.snapshot.tasks.isEmpty
                else { throw UserIssue("Unexpected source or activity before review.") }
                studio.searchFolder(folder, review: pick)
                try await self.wait(studio) { !pick.busy }
                let match = try XCTUnwrap(pick.results?.matches.first { $0.relative == "Book club.txt" })
                studio.inspectMatch(match, in: pick, read: true)
                try await self.wait(studio) { !pick.busy }
                guard pick.phase == .excerpt, pick.evidence?.excerpt.contains(expected) == true else {
                    throw UserIssue("Missing local roster.")
                }
                pick.phase = .outline
                studio.runOutline(pick)
                try await self.wait(studio) {
                    studio.inquiry?.phase == .excerpt && studio.inquiry?.busy == false
                }
                let review = try XCTUnwrap(studio.inquiry)
                guard review.included.isEmpty, review.sources.count == 1,
                    let source = review.sources.first, let task = studio.reviewedResult(source),
                    task.isLocalExcerpt, task.preview?["origin"]?.string == Studio.webOrigin(url),
                    task.history.count == 1, task.history[0].hasPrefix("read · VERIFIED"),
                    task.summary.localizedCaseInsensitiveContains(author)
                else { throw UserIssue("No verified catalogue author.") }
                review.included.insert(source.id)
                let evidence = try XCTUnwrap(studio.selectedEvidence(review))
                guard evidence.excerpt.contains(roster), evidence.excerpt.contains(task.summary)
                else { throw UserIssue("The complete evidence wasn't selected.") }
                studio.prepareResponse(review)
                try await self.wait(studio) { !review.busy }
                let words = Set(review.body.lowercased().split { !$0.isLetter }.map(String.init))
                let choices = assignments.map(\.1).filter { words.contains($0.lowercased()) }
                print(
                    "ORBIT_PUBLIC book club", book, "expected", expected, "choices", choices, "calls",
                    review.spentCalls)
                XCTAssertEqual(review.phase, .answer)
                XCTAssertEqual(review.answerProvider, .apple)
                XCTAssertEqual(review.spentCalls, 1)
                XCTAssertEqual(choices, [expected])
                XCTAssertTrue(
                    words.isDisjoint(with: [
                        "not", "unknown", "maybe", "cannot", "insufficient", "unclear",
                    ]))
            }
        }

        func testCompareCatalogueWithRoster() async throws {
            try await readingGroup(book: 1342, author: "Jane Austen")
        }

        func testDifferentCatalogueAndRoster() async throws {
            try await readingGroup(book: 11, author: "Lewis Carroll")
        }

        func testAnotherCatalogueAndRoster() async throws {
            try await readingGroup(book: 2701, author: "Herman Melville")
        }

        func testTwoPublicationDates() async throws {
            let first = "https://www.rfc-editor.org/rfc/rfc9110.html"
            let second = "https://www.rfc-editor.org/rfc/rfc8259.html"
            try await isolated([first, second]) { studio in
                studio.draft =
                    "Compare the publication dates on \(first) and \(second) and tell me both months and years."
                studio.submit()
                try await self.wait(studio) { studio.inquiry?.busy == false }
                let review = try XCTUnwrap(studio.inquiry)
                let plan = try XCTUnwrap(review.proposal?.command)
                guard
                    plan.steps.map(\.destination)
                        == [first, second].map({
                            .website(url: $0, instruction: "Read the visible text")
                        })
                else {
                    throw UserIssue("Unexpected destinations or operation.")
                }
                studio.runOutline(review)
                try await self.wait(studio) { studio.inquiry?.phase == .excerpt }
                let selection = try XCTUnwrap(studio.inquiry)
                let tasks = selection.sources.compactMap { studio.reviewedResult($0) }
                XCTAssertEqual(tasks.count, 2)
                XCTAssertTrue(selection.included.isEmpty)
                for task in tasks {
                    XCTAssertTrue(task.isLocalExcerpt)
                    XCTAssertTrue(task.history.allSatisfy { $0.hasPrefix("read · VERIFIED") })
                }
                selection.included = Set(tasks.map(\.id))
                studio.prepareResponse(selection)
                try await self.wait(studio) { !selection.busy }
                let expected = ["June 2022", "December 2017"]
                let found = zip(tasks, expected).map { task, date in
                    task.summary.localizedCaseInsensitiveContains(date)
                }
                let matched = expected.map { selection.body.localizedCaseInsensitiveContains($0) }
                print(
                    "ORBIT_PUBLIC RFC pair", "calls", selection.spentCalls, "matches", matched,
                    "grounding", found)
                XCTAssertEqual(selection.answerProvider, .apple)
                XCTAssertEqual(selection.phase, .answer)
                XCTAssertEqual(selection.spentCalls, 1)
                XCTAssertEqual(found, [true, true])
                XCTAssertEqual(matched, [true, true])
            }
        }
    }
#endif
