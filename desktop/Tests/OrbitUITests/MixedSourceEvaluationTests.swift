#if ORBIT_ENGINE_TEST && ORBIT_APPLE_MODEL_TEST && ORBIT_LOCAL_SYNTHESIS_TESTS
    import Foundation
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    /// Hold out the answer from both the instruction and the file. Neither
    /// source alone identifies which of the three piers is the booked one.
    @MainActor final class MixedSourceEvaluationTests: XCTestCase {
        private struct Crossing {
            let routes = ["Lagoon", "Meadow", "Valley"].shuffled()
            let piers = ["Hazel", "Cedar", "Rowan"].shuffled()
            let booked = Int.random(in: 0..<3)
            var reservation: String { "Your confirmed ferry crossing is \(routes[booked])." }
            var board: String {
                routes.indices.map { "\(routes[$0]) departs from \(piers[$0]) Pier." }
                    .joined(separator: " ")
            }

            func correct(_ answer: String) -> Bool {
                let words = Set(answer.lowercased().split { !$0.isLetter }.map(String.init))
                let named = piers.filter { words.contains($0.lowercased()) }
                return named == [piers[booked]]
                    && !routes.indices.contains {
                        $0 != booked && words.contains(routes[$0].lowercased())
                    }
                    && words.isDisjoint(with: [
                        "not", "insufficient", "unknown", "unclear", "maybe", "cannot", "wrong",
                    ])
            }
        }

        func testBookingAndDepartureBoard() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let sample = Crossing()
            let root = URL(filePath: "/private/tmp/orbit-mixed-\(UUID().uuidString)")
            let engine = root.appending(path: "Engine")
            let folder = root.appending(path: "Tickets")
            let studio = Studio(testDirectory: engine)
            let server = Process()
            let files = FileManager.default
            func cleanup() async {
                await studio.shutdown()
                if server.isRunning { server.terminate() }
                for _ in 0..<100 where server.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
                XCTAssertFalse(server.isRunning)
                if !server.isRunning { try? files.removeItem(at: root) }
            }
            do {
                for directory in [root, engine, folder] {
                    try files.createDirectory(
                        at: directory, withIntermediateDirectories: false,
                        attributes: [.posixPermissions: 0o700])
                }
                try sample.reservation.write(
                    to: folder.appending(path: "Ferry booking.txt"), atomically: true, encoding: .utf8)
                let helper = studio.config.projectRoot.appending(
                    path: "engine/tests/desktop_practice.py")
                server.executableURL = studio.config.python
                server.arguments = [
                    "-I", "-B", "-c",
                    """
                    import runpy, sys
                    from pathlib import Path
                    runpy.run_path(sys.argv[1])["serve"](Path(sys.argv[2]), "mixed", sys.argv[3].encode(), ())
                    """,
                    helper.path, root.path,
                    "<!doctype html><title>Harbour</title><h1>Departure board</h1><p>\(sample.board)</p>",
                ]
                server.environment = ["LANG": "C"]
                try server.run()
                let ready = root.appending(path: "ready")
                for _ in 0..<200 where server.isRunning && !files.fileExists(atPath: ready.path) {
                    try await Task.sleep(for: .milliseconds(25))
                }
                let url = try String(contentsOf: ready, encoding: .ascii)
                guard server.isRunning, let origin = Studio.webOrigin(url),
                    origin.hasPrefix("http://127.0.0.1:"), url.hasPrefix(origin + "/")
                else { throw UserIssue("Expected the private loopback server.") }
                studio.preferences.onboarded = true
                studio.preferences.startMode = .background
                studio.preferences.provider = .apple
                studio.preferences.localOnly = true
                studio.preferences.readOnly = true
                studio.preferences.openSitesInChrome = false
                studio.preferences.sites = [origin]
                await studio.connect()
                guard studio.connection == .online else { throw UserIssue("No private test engine.") }
                studio.newAgent()
                let goal =
                    "Read my ferry booking file on this Mac and the departure board at \(url), then tell me which pier my booked crossing leaves from."
                let expected = sample.piers[sample.booked]
                do {
                    let result = try await evaluate(studio, goal: goal, folder: folder, url: url)
                    // A guess cannot pass if a verified source missed the relevant facts.
                    guard result.reservation == sample.reservation,
                        result.board.localizedCaseInsensitiveContains(sample.routes[sample.booked]),
                        result.board.localizedCaseInsensitiveContains(expected)
                    else {
                        throw UserIssue("Evidence coverage: a verified result omitted a required fact.")
                    }
                    guard sample.correct(result.answer) else {
                        throw UserIssue("Incorrect answer: \(result.answer)")
                    }
                    print("Mixed-source end-to-end PASS. Expected \(expected). Answer: \(result.answer)")
                } catch {
                    // A separate synthesis check cannot rescue an end-to-end miss.
                    let problem = (error as? UserIssue)?.message ?? "Unexpected evaluation error."
                    print("Mixed-source end-to-end MISS. Expected \(expected). \(problem)")
                    let diagnosis: String
                    do {
                        let request = try await studio.protectText(RoutingText(goal).masked)
                        let evidence = try await studio.protectText(
                            "[1]\n\(sample.reservation)\n\n[2]\n\(sample.board)")
                        let independent = try await LocalPlanner.answer(
                            request: request.text, evidence: evidence.text, maxTokens: 8192)
                        let score = sample.correct(independent.value) ? "PASS" : "MISS"
                        diagnosis = "\(score). Expected \(expected). Answer: \(independent.value)"
                    } catch {
                        diagnosis = "unavailable."
                    }
                    XCTFail("End-to-end miss. \(problem) Separate synthesis \(diagnosis)")
                }
                XCTAssertNil(studio.pendingRemote)
                XCTAssertEqual(
                    try String(contentsOf: root.appending(path: "events"), encoding: .ascii), "")
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }

        private func evaluate(_ studio: Studio, goal: String, folder: URL, url: String) async throws
            -> (answer: String, reservation: String, board: String)
        {
            func wait(_ stage: String, until ready: () -> Bool) async throws {
                for _ in 0..<1200 {
                    if let issue = studio.problem { throw UserIssue("\(stage) command: \(issue)") }
                    if let issue = studio.inquiry?.error { throw UserIssue("\(stage) review: \(issue)") }
                    if let issue = studio.destinations?.reason {
                        throw UserIssue("\(stage) destination: \(issue)")
                    }
                    if ready() { return }
                    try await Task.sleep(for: .milliseconds(25))
                }
                throw UserIssue("Timed out during \(stage).")
            }

            studio.draft = goal
            studio.submit()
            try await wait("planner") { studio.inquiry?.busy == false }
            XCTAssertTrue(studio.snapshot.tasks.isEmpty, "An unreviewed plan started a task.")
            guard let proposal = studio.inquiry, let route = proposal.proposal,
                route.answer, route.search != nil, !route.compose
            else { throw UserIssue("The planner omitted a file search or the answer.") }
            let steps = (route.beforeSearch?.steps ?? []) + (route.command?.steps ?? [])
            guard steps.count == 1, case .website(let destination, _) = steps[0].destination,
                destination == url
            else { throw UserIssue("The proposed destinations did not match the named website.") }
            if route.beforeSearch != nil {
                studio.runOutline(proposal)
                try await wait("website") { studio.inquiry?.phase == .filters }
            }
            guard let pick = studio.inquiry, pick.phase == .filters, pick.folder == nil else {
                throw UserIssue("No folder review.")
            }
            studio.searchFolder(folder, review: pick)
            try await wait("filename search") { !pick.busy }
            guard let match = pick.results?.matches.first(where: { $0.relative == "Ferry booking.txt" })
            else { throw UserIssue("No booking matched the proposed filename filter.") }
            studio.inspectMatch(match, in: pick, read: true)
            try await wait("excerpt") { !pick.busy }
            guard pick.evidence != nil, pick.phase == .excerpt else {
                throw UserIssue("No file excerpt.")
            }
            if route.command != nil {
                // Same transition as the button “Use for answer and review next steps”.
                pick.phase = .outline
                studio.runOutline(pick)
                // The excerpt pane appears before revalidating the selected
                // file after an intervening website read.
                try await wait("website") {
                    studio.inquiry?.phase == .excerpt && studio.inquiry?.busy == false
                }
            }
            guard let review = studio.inquiry, review.answering, let file = review.evidence,
                review.sources.count == 1, let source = review.sources.first,
                review.included.isEmpty, let page = studio.reviewedResult(source),
                page.preview?["origin"]?.string == Studio.webOrigin(url)
            else { throw UserIssue("The website did not provide a verified source for this answer.") }
            review.included.insert(source.id)
            guard let chosen = try studio.selectedEvidence(review),
                chosen.excerpt.contains(file.excerpt), chosen.excerpt.contains(page.summary)
            else { throw UserIssue("Source selection omitted an approved excerpt.") }
            studio.prepareResponse(review)
            try await wait("answer") { !review.busy }
            guard review.phase == .answer, review.answerProvider == .apple else {
                throw UserIssue("No on-device answer was displayed.")
            }
            return (review.body, file.excerpt, page.summary)
        }
    }
#endif
