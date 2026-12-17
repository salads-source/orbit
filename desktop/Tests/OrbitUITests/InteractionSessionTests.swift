#if ORBIT_ENGINE_TEST && ORBIT_APPLE_MODEL_TEST && ORBIT_INTERACTION_TEST
    import Foundation
    import InteractionSupport
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    /// Opt-in evaluation of the app's own Automatic command entry point.
    /// Only isolated loopback sites, fresh storage and Apple's actual system
    /// model. Every test advances through Studio; the observer only vetoes.
    @MainActor final class InteractionSessionTests: XCTestCase {
        enum Issue: String, Error { case client, destination, permission, score, timeout }
        let trace = ProcessInfo.processInfo.environment["ORBIT_SYNTHETIC_TRACE"] == "1"

        func testLoopbackCommands() async throws {
            if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
            let root = URL(filePath: "/private/tmp/orbit-i-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let app = Studio(testDirectory: root)
            let fixtures = [InteractionFixture(.session), InteractionFixture(.play)]
            func close() async {
                await app.shutdown()
                for fixture in fixtures { await fixture.close() }
            }
            do {
                var sites = [InteractionSite]()
                for fixture in fixtures {
                    let catalog = try await fixture.open(app.config)
                    print("Interactive fixture", fixture.kind.rawValue, fixture.seed)
                    sites += catalog.tasks.map {
                        InteractionSite(entry: $0, origin: catalog.origin, fixture: fixture)
                    }
                }
                app.environment = .unavailable
                app.preferences.onboarded = true
                app.preferences.provider = .apple
                app.preferences.decision = nil
                app.preferences.localOnly = true
                app.preferences.sites = Set(sites.map(\.origin))
                app.preferences.allowWwwRedirect = false
                app.preferences.shareImage = false
                app.preferences.openSitesInChrome = false
                app.preferences.headless = true
                app.preferences.startMode = .background
                app.preferences.keepWebsiteReady = true
                app.preferences.maxSteps = 10
                app.preferences.maxRetries = 0
                app.preferences.quickScroll = false
                app.preferences.plannerScroll = false
                await app.connect()
                guard app.isTesting, app.connection == .online, app.snapshot.tasks.isEmpty else {
                    throw Issue.client
                }
                var score = 0
                for (index, site) in sites.enumerated() {
                    let fixture = try XCTUnwrap(site.fixture)
                    app.newAgent()
                    guard app.target == "automatic", app.mode == .background, app.verifyText.isEmpty,
                        !app.finishOnMatch, app.snapshot.tasks.count == index
                    else { throw Issue.destination }
                    app.draft = "Open \(site.entry.url) and \(site.entry.goal)"
                    let start = ContinuousClock.now
                    var used = [InteractionPermit]()
                    var reviewed = Set<String>()
                    var taskID: String?
                    var follow = false
                    var issue: Issue?
                    var ok = false
                    app.submit()
                    do {
                        while ContinuousClock.now < start.advanced(by: .seconds(110)) {
                            try await Task.sleep(for: .milliseconds(60))
                            guard app.connection == .online, app.problem == nil, !app.confirmRemote,
                                app.snapshot.bindings.isEmpty, !app.snapshot.browserConnected,
                                app.inquiry == nil, app.destinations == nil, app.pendingRemote == nil,
                                app.preferences.localOnly, fixture.child.isRunning
                            else { throw Issue.client }
                            guard let task = app.commandAgent, !app.launching else { continue }
                            if taskID == nil { taskID = task.id }
                            guard task.id == taskID, task.target == "web", task.provider == "apple",
                                task.mode == .autonomous,
                                app.snapshot.tasks.count == index + 1,
                                task.metrics["screenshots_transmitted"]?.double == 0
                            else { throw Issue.destination }
                            if follow && task.goal == site.entry.goal { continue }
                            guard task.goal == (follow ? site.entry.followup : site.entry.goal) else {
                                throw Issue.destination
                            }
                            if let prompt = task.confirmation {
                                if !reviewed.insert(prompt.nonce).inserted { continue }
                                let view = try InteractionPage(task, origin: site.origin)
                                if trace { print("Synthetic review", site.name, prompt.description) }
                                guard !follow, task.state == .waitingForUser,
                                    prompt.expiresAt > Date().timeIntervalSince1970,
                                    let permit = site.permit(prompt, view: view, used: used, first: nil)
                                else { throw Issue.permission }
                                used.append(permit)
                                app.decide(task, allow: true)
                                continue
                            }
                            guard
                                task.state == .waitingForUser || task.state == .paused
                                    || task.state.isTerminal
                            else { continue }
                            if trace {
                                print(
                                    "Synthetic stop", site.name, task.summary,
                                    task.history.map { $0.prefix(24) })
                            }
                            guard task.state == .waitingForUser, task.awaitingInstruction == true,
                                app.readyWorkspace == task.id,
                                task.preview?["origin"]?.string == site.origin,
                                task.preview?["image"] == nil,
                                used.count == site.entry.maxActions, !task.history.isEmpty,
                                task.metrics["llm_calls"]?.double ?? 0 > 0
                            else { throw Issue.score }
                            var changes = [String]()
                            for row in task.history {
                                let fields = row.components(separatedBy: " · ")
                                guard fields.count >= 2, fields[1] == "VERIFIED",
                                    fields.count == 2 || ["read", "extract"].contains(fields[0])
                                else { throw Issue.score }
                                if !["read", "extract", "wait"].contains(fields[0]) {
                                    changes.append(fields[0])
                                }
                            }
                            guard changes == used.map(\.verb) else { throw Issue.score }
                            if let next = site.entry.followup, !follow {
                                follow = true
                                app.draft = next
                                app.submit()
                                continue
                            }
                            if follow && task.history.last?.hasPrefix("read · VERIFIED") != true {
                                throw Issue.score
                            }
                            ok = true
                            break
                        }
                        if !ok { issue = .timeout }
                    } catch { issue = error as? Issue ?? .client }
                    let result = app.commandAgent
                    if let result, !result.state.isTerminal {
                        app.control(ok ? .finishWorkspace : .cancel, result.id)
                        for _ in 0..<150 where app.commandAgent?.state.isTerminal != true {
                            try await Task.sleep(for: .milliseconds(30))
                        }
                        guard app.commandAgent?.state.isTerminal == true else { throw Issue.client }
                    }
                    let state = try fixture.score(site.entry)
                    ok =
                        ok && app.commandAgent?.state == .completed && state.passed
                        && state.rejected == 0
                        && state.correct(follow ? result?.summary : nil)
                        && state.writes == site.entry.expectedWrites
                        && state.clicks == used.filter({ $0.verb == "click" }).count
                    print(
                        "APPLE_INTERACTION", site.name, "passed", ok, "issue", issue?.rawValue ?? "none",
                        "inputs", used.count, "clicks", state.clicks, "commits", state.writes, "record",
                        state.passed,
                        "calls", result?.metrics["llm_calls"]?.double ?? 0, "elapsed",
                        start.duration(to: .now))
                    if ok { score += 1 }
                }
                print("APPLE_INTERACTION total", score, "of", sites.count)
                XCTAssertEqual(
                    score, sites.count,
                    "One or more workflows missed their independently checked outcome.")
            } catch {
                await close()
                throw error
            }
            await close()
        }
    }
#endif
