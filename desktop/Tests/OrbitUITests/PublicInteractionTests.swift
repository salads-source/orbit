#if ORBIT_ENGINE_TEST && ORBIT_APPLE_MODEL_TEST && ORBIT_PUBLIC_WEB_TESTS
    import Foundation
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    /// Real public pages, never part of the offline suite. All actions come
    /// from Studio, the on-device planner and the production engine. Checks
    /// below can reject a proposal, never supply the planner a target ID.
    @MainActor final class PublicInteractionTests: XCTestCase {
        func testBookCategory() async throws {
            let site = "https://books.toscrape.com"
            // The category name is already visible in the sidebar. An
            // independent result must come from the new document itself.
            // Use a complete word boundary. "Noah" alone precedes a
            // possessive apostrophe in the other title and is only a prefix.
            let marker = "See America"
            try await exercise(
                url: site + "/", goal: "click the Travel category", check: marker,
                approve: { before, prompt in
                    let links = before.matches("link", "Travel")
                    guard before.matches("heading", "All products").count == 1,
                        before.matches("heading", "Travel").isEmpty,
                        !before.contains(marker), !before.contains("Full Moon over Noah"),
                        links.count == 1, let id = links.first?["id"]?.string,
                        prompt.verb.rawValue == "click",
                        prompt.description == "Click → web · \(site) · link “Travel” (\(id))"
                    else { throw UserIssue("Only the original Travel category link can be approved.") }
                },
                verify: { before, after, task in
                    XCTAssertGreaterThan(after.generation, before.generation)
                    XCTAssertTrue(after.matches("heading", "All products").isEmpty)
                    XCTAssertEqual(after.matches("heading", "Travel").count, 1)
                    XCTAssertTrue(after.contains(marker))
                    XCTAssertTrue(after.contains("Full Moon over Noah"))
                    XCTAssertEqual(task.history, ["click · VERIFIED"])
                    XCTAssertEqual(task.metrics["local_completions"]?.double, 1)
                })
        }

        func testSelectAnOptionWithoutSubmitting() async throws {
            let site = "https://www.selenium.dev"
            let startingOption = "Open this select menu"
            // A field value cannot serve as independent early completion
            // evidence. Require the planner to finish, then check the same
            // control, the unchanged document and the still-open form.
            try await exercise(
                url: site + "/selenium/web/web-form.html", goal: "select Two in the dropdown",
                check: "Two", earlyFinish: false,
                approve: { before, prompt in
                    let menus = before.matches("combobox", startingOption)
                    guard before.matches("heading", "Web form").count == 1,
                        before.matches("button", "Submit").count == 1,
                        before.matches("combobox", "Two").isEmpty,
                        menus.count == 1, let id = menus.first?["id"]?.string,
                        prompt.verb.rawValue == "select",
                        prompt.description
                            == "Select “Two” → web · \(site) · combobox “\(startingOption)” (\(id))"
                    else { throw UserIssue("Only selecting Two on the unsubmitted form is permitted.") }
                },
                verify: { before, after, task in
                    let id = try XCTUnwrap(
                        before.matches("combobox", startingOption).first?["id"]?.string)
                    print(
                        "Public form witness", "same menu now Two",
                        after.matches("combobox", "Two").compactMap { $0["id"]?.string } == [id],
                        "same document", before.generation == after.generation,
                        "form retained", after.matches("heading", "Web form").count == 1)
                    XCTAssertEqual(after.generation, before.generation)
                    XCTAssertEqual(after.matches("heading", "Web form").count, 1)
                    XCTAssertEqual(after.matches("button", "Submit").count, 1)
                    XCTAssertTrue(after.matches("combobox", startingOption).isEmpty)
                    XCTAssertEqual(
                        after.matches("combobox", "Two").compactMap { $0["id"]?.string }, [id])
                    XCTAssertEqual(task.history, ["select · VERIFIED"])
                    XCTAssertGreaterThanOrEqual(task.metrics["llm_calls"]?.double ?? 0, 2)
                })
        }

        /// Public demo backed by the disposable profile's local storage.
        /// Only the fixed input and one Enter on the same field may proceed.
        func testAddAnItemUsingReturn() async throws {
            let site = "https://demo.playwright.dev"
            let item = "Sample " + String(Int.random(in: 100...999))
            let field = "What needs to be done?"
            var approvedField: String?
            try await exercise(
                url: site + "/todomvc/",
                goal: "Type \(item) into the What needs to be done field, then press Enter",
                check: "", earlyFinish: false,
                approve: { page, prompt in
                    let matches = page.matches("textbox", field)
                    guard matches.count == 1, let id = matches.first?["id"]?.string,
                        !page.contains(item), prompt.verb.rawValue == "type",
                        prompt.description
                            == "Type “\(item)” → web · \(site) · textbox “\(field)” (\(id))"
                    else { throw UserIssue("Withheld an unexpected input proposal.") }
                    approvedField = id
                },
                second: { page, prompt in
                    let updated = "\(field): \(item)"
                    guard let id = approvedField,
                        page.matches("textbox", updated).compactMap({ $0["id"]?.string }) == [id],
                        prompt.verb.rawValue == "press",
                        prompt.description
                            == "Press “Enter” → web · \(site) · textbox “\(updated)” (\(id))"
                    else { throw UserIssue("Withheld a key on an unexpected field or value.") }
                },
                verify: { before, after, task in
                    XCTAssertEqual(after.generation, before.generation)
                    XCTAssertEqual(after.matches("textbox", field).count, 1)
                    XCTAssertTrue(
                        after.rows.contains { row in
                            row["role"]?.string != "textbox" && row["text"]?.string == item
                        })
                    XCTAssertEqual(task.history, ["type · VERIFIED", "press · VERIFIED"])
                    XCTAssertGreaterThanOrEqual(task.metrics["llm_calls"]?.double ?? 0, 3)
                })
        }

        private struct Page {
            let rows: [JSONValue]
            let generation: Double
            let observation: String

            init(_ task: Agent, site: String) throws {
                guard let view = task.preview, view["origin"]?.string == site,
                    view["source"]?.string == "playwright",
                    let revision = view["generation"]?.double,
                    let id = view["observation_id"]?.string,
                    case .array(let elements) = view["elements"], !elements.isEmpty
                else { throw UserIssue("No filtered observation from the authorised page.") }
                rows = elements
                generation = revision
                observation = id
            }

            func matches(_ role: String, _ text: String) -> [JSONValue] {
                rows.filter { $0["role"]?.string == role && $0["text"]?.string == text }
            }

            func contains(_ value: String) -> Bool {
                rows.contains { $0["text"]?.string?.contains(value) == true }
            }
        }

        private func exercise(
            url: String, goal: String, check: String, earlyFinish: Bool = true,
            approve: (Page, Confirmation) throws -> Void,
            second: ((Page, Confirmation) throws -> Void)? = nil,
            verify: (Page, Page, Agent) throws -> Void
        ) async throws {
            guard ProcessInfo.processInfo.environment["ORBIT_PUBLIC_TESTS"] == "1" else {
                throw XCTSkip("Set ORBIT_PUBLIC_TESTS=1 to contact the public test sites.")
            }
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let site = try XCTUnwrap(Studio.webOrigin(url))
            let root = URL(fileURLWithPath: "/private/tmp/orbit-public-\(UUID().uuidString)")
            let files = FileManager.default
            try files.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer {
                do { try files.removeItem(at: root) } catch {
                    XCTFail("The temporary test profile could not be removed.")
                }
            }
            let studio = Studio(testDirectory: root)
            studio.environment = .unavailable
            studio.preferences.onboarded = true
            studio.preferences.provider = .apple
            studio.preferences.decision = nil
            studio.preferences.localOnly = true
            studio.preferences.sites = [site]
            studio.preferences.allowWwwRedirect = false
            studio.preferences.shareImage = false
            studio.preferences.openSitesInChrome = false
            studio.preferences.headless = true
            studio.preferences.startMode = .background
            studio.preferences.keepWebsiteReady = false
            studio.preferences.maxSteps = 3
            studio.preferences.maxRetries = 0
            studio.preferences.quickScroll = false
            studio.preferences.plannerScroll = false
            await studio.connect()
            do {
                guard studio.isTesting, studio.connection == .online, studio.snapshot.tasks.isEmpty
                else { throw UserIssue("Expected a new private engine.") }
                studio.newAgent()
                studio.verifyText = check
                studio.finishOnMatch = earlyFinish
                studio.draft = "Open \(url) and \(goal)"
                try await runOnce(
                    studio, site: site, goal: goal, approve: approve, second: second, verify: verify)
            } catch {
                print("Public interaction stopped before teardown", error.localizedDescription)
                await studio.shutdown()
                throw error
            }
            await studio.shutdown()
        }

        private func runOnce(
            _ studio: Studio, site: String, goal: String,
            approve: (Page, Confirmation) throws -> Void,
            second: ((Page, Confirmation) throws -> Void)?,
            verify: (Page, Page, Agent) throws -> Void
        ) async throws {
            let start = ContinuousClock.now
            let command = studio.draft
            var before: Page?
            var approved = Set<String>()
            var taskID: String?
            defer {
                let task = studio.commandAgent
                print(
                    "Public interaction", command, "duration", start.duration(to: .now),
                    "state", task?.state.rawValue ?? "no task", "approvals", approved.count,
                    "calls", task?.metrics["llm_calls"]?.double ?? 0,
                    "tokens", task?.metrics["combined_tokens"]?.double ?? 0,
                    "generation", before?.generation ?? -1, task?.preview?["generation"]?.double ?? -1,
                    "history", task?.history ?? [])
            }
            studio.submit()
            while ContinuousClock.now < start.advanced(by: .seconds(65)) {
                try await Task.sleep(for: .milliseconds(50))
                if let issue = studio.problem { throw UserIssue(issue) }
                guard studio.connection == .online, studio.target == "automatic",
                    studio.mode == .background, studio.inquiry == nil, !studio.confirmRemote,
                    studio.pendingRemote == nil, studio.snapshot.bindings.isEmpty
                else { throw UserIssue("Unexpected routing or provider request.") }
                guard let task = studio.commandAgent else { continue }
                if taskID == nil { taskID = task.id }
                guard task.id == taskID, task.provider == "apple", task.mode == .autonomous,
                    task.target == "web", task.goal == goal, studio.snapshot.tasks.count == 1
                else { throw UserIssue("Unexpected task, planner or destination.") }
                let settled =
                    task.state.isTerminal || task.state == .paused
                    || task.state == .waitingForUser
                if let before, settled, task.history.count >= (second == nil ? 1 : 2) {
                    // Record the observed state even if the planner would
                    // continue. That outcome still fails the completion test.
                    let after = try Page(task, site: site)
                    XCTAssertNotEqual(before.observation, after.observation)
                    XCTAssertGreaterThan(task.metrics["llm_calls"]?.double ?? 0, 0)
                    XCTAssertGreaterThan(task.metrics["combined_tokens"]?.double ?? 0, 0)
                    XCTAssertEqual(task.metrics["screenshots_transmitted"]?.double, 0)
                    try verify(before, after, task)
                    if task.state == .completed { return }
                }
                if let prompt = task.confirmation {
                    if approved.contains(prompt.nonce) { continue }
                    let page = try Page(task, site: site)
                    if approved.isEmpty && task.history.isEmpty {
                        try approve(page, prompt)
                        before = page
                    } else if approved.count == 1, let second, let before,
                        page.generation == before.generation,
                        page.observation != before.observation,
                        task.history == ["type · VERIFIED"]
                    {
                        try second(page, prompt)
                    } else {
                        throw UserIssue(
                            "Additional \(prompt.verb.rawValue) withheld. No additional approval given.")
                    }
                    approved.insert(prompt.nonce)
                    studio.decide(task, allow: true)
                    continue
                }
                if settled {
                    throw UserIssue("The task did not complete. \(task.summary)")
                }
            }
            throw UserIssue("Timed out waiting for the public interaction.")
        }
    }
#endif
