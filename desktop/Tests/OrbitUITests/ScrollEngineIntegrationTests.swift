#if ORBIT_ENGINE_TEST
    import Foundation
    import OrbitCore
    import OrbitKeychain
    import XCTest
    @testable import OrbitUI

    private actor ScrollCredentials: CredentialStore {
        private(set) var reads = 0
        func get(_ account: String) throws -> String? {
            reads += 1
            throw UserIssue("A local scroll attempted to load a provider credential.")
        }
        func save(_ key: String, account: String) { XCTFail("Unexpected credential write") }
        func remove(account: String?) { XCTFail("Unexpected credential removal") }
    }

    /// Real Swift submission, child engine, native host and extension. The
    /// independent Chrome witness checks focus, selection and scroll distance.
    @MainActor final class ScrollEngineIntegrationTests: XCTestCase {
        private struct Destination: Decodable {
            let origin: String
            let tabId: Int
            let windowId: Int
        }

        private func wait(
            _ studio: Studio, _ peer: Process, for step: String, until condition: () -> Bool
        ) async throws {
            for _ in 0..<800 {
                if let issue = studio.problem { throw UserIssue("\(step) · \(issue)") }
                guard !studio.confirmRemote, studio.pendingRemote == nil else {
                    throw UserIssue("Unexpected request to contact a provider for a direct scroll.")
                }
                if condition() { return }
                guard peer.isRunning else { throw UserIssue("Chrome witness stopped during \(step).") }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw UserIssue("Timed out during \(step). \(studio.commandAgent?.summary ?? "")")
        }

        private func verify(
            _ task: Agent, on destination: Destination, in studio: Studio, completed: Int
        ) throws {
            guard let tab = studio.currentTab(for: task), tab.origin == destination.origin,
                tab.tabId == destination.tabId, tab.windowId == destination.windowId,
                task.target == tab.target, task.mode == .background, studio.target == "automatic",
                let preview = task.preview, preview["origin"]?.string == tab.origin,
                preview["source"]?.string == "chrome",
                preview["available_actions"] == .array([.string("scroll")]),
                preview.formatted.contains("Visible waypoint")
            else { throw UserIssue("Unexpected scroll assignment, capabilities or preview.") }
            let exposed = preview.formatted + task.summary + task.history.joined()
            for marker in [
                "OTHER-WINDOW-PRIVATE", "HIDDEN-SCROLL-MARKER", "RESTRICTED-CANARY-73",
                "DO-NOT-READ-TEST-ONLY", "taylor@example.invalid", "S1234567D",
            ] {
                XCTAssertFalse(exposed.contains(marker))
            }
            XCTAssertEqual(task.history, Array(repeating: "scroll · VERIFIED", count: completed))
            XCTAssertEqual(task.directScroll, studio.preferences.quickScroll ? .immediate : .review)
            XCTAssertEqual(task.metrics["direct_scrolls"]?.double ?? 0, Double(completed))
            XCTAssertEqual(task.metrics["llm_calls"]?.double, 0)
            XCTAssertEqual(task.metrics["decision_llm_calls"]?.double ?? 0, 0)
            XCTAssertEqual(task.metrics["screenshots_transmitted"]?.double, 0)
            XCTAssertGreaterThan(task.metrics["privacy_redactions"]?.double ?? 0, 0)
        }

        func testCurrentChromeTabReviewedAndQuickScrollsAreLocal() async throws {
            let root = URL(fileURLWithPath: "/private/tmp/orbit-scroll-\(UUID().uuidString)")
            let files = FileManager.default
            try files.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let store = ScrollCredentials()
            let studio = Studio(testDirectory: root, credentials: CredentialSession(store: store))
            let peer = Process()
            func close() async {
                if peer.isRunning { peer.terminate() }
                await studio.shutdown()
                for _ in 0..<200 where peer.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
                XCTAssertFalse(peer.isRunning)
                if !peer.isRunning { try? files.removeItem(at: root) }
                let reads = await store.reads
                XCTAssertEqual(reads, 0)
            }
            do {
                XCTAssertFalse(studio.preferences.quickScroll)
                studio.preferences.onboarded = true
                studio.preferences.startMode = .background
                studio.preferences.localOnly = false
                studio.preferences.provider = .openai
                studio.preferences.decision = .openai
                studio.preferences.activeProfile.model = "synthetic"
                studio.preferences.activeProfile.endpoint = "https://provider.orbit.invalid/v1"
                studio.preferences.activeProfile.approvedEndpoint = "https://provider.orbit.invalid/v1"
                studio.customPatterns = "HIDDEN-SCROLL-MARKER\nRESTRICTED-CANARY-73"
                studio.environment.foreground = {
                    CommandApp(
                        name: "Test Chrome", bundle: "com.google.Chrome",
                        url: root.appending(path: "Fixture.app"), pid: 42)
                }
                await studio.connect()
                guard studio.connection == .online else { throw UserIssue("No private engine.") }
                let helper = studio.config.projectRoot.appending(path: "engine/tests/desktop_scroll.py")
                peer.executableURL = studio.config.python
                peer.arguments = ["-I", "-B", helper.path, root.path]
                try peer.run()
                var approvals = Set<String>()
                var ids = Set<String>()
                for (index, count) in [1, 3, 3, 1].enumerated() {
                    try await wait(studio, peer, for: "current tab") {
                        files.fileExists(atPath: root.appending(path: "ready-\(index)").path)
                            && studio.snapshot.browserStatus?.current == true
                    }
                    let destination = try Wire.decode(
                        Destination.self, Data(contentsOf: root.appending(path: "target")))
                    guard destination.origin.hasPrefix("http://127.0.0.1:") else {
                        throw UserIssue("Expected a temporary loopback fixture.")
                    }
                    if index == 0 { studio.preferences.sites = [destination.origin] }
                    if index == 2 { studio.preferences.quickScroll = true }
                    if index == 3 { studio.preferences.quickScroll = false }
                    studio.newAgent()
                    studio.draft = count == 1 ? "Scroll down" : "Scroll down 3 times"
                    studio.submit()
                    if !studio.preferences.quickScroll {
                        for step in 0..<count {
                            try await wait(studio, peer, for: "scroll review") {
                                guard let task = studio.commandAgent else { return false }
                                if let prompt = task.confirmation {
                                    return !approvals.contains(prompt.nonce)
                                }
                                return task.state.isTerminal || task.state == .paused
                            }
                            let task = try XCTUnwrap(studio.commandAgent)
                            try verify(task, on: destination, in: studio, completed: step)
                            guard let prompt = task.confirmation, prompt.verb.rawValue == "scroll",
                                prompt.description.contains(destination.origin),
                                prompt.description.contains("down"),
                                count == 1 || prompt.description.hasSuffix("\(step + 1) of \(count)"),
                                approvals.insert(prompt.nonce).inserted
                            else { throw UserIssue("Unexpected scroll proposal. \(task.summary)") }
                            try Data().write(to: root.appending(path: "review-\(index)-\(step)"))
                            try await wait(studio, peer, for: "pre-approval scroll position") {
                                files.fileExists(
                                    atPath: root.appending(path: "checked-\(index)-\(step)").path)
                            }
                            if step == 0 { studio.foregroundChanged() }
                            studio.decide(task, allow: true)
                        }
                    }
                    try await wait(studio, peer, for: "verified scrolls") {
                        guard let task = studio.commandAgent else { return false }
                        if let prompt = task.confirmation { return !approvals.contains(prompt.nonce) }
                        return task.state.isTerminal || task.state == .paused
                            || task.state == .waitingForUser
                    }
                    let result = try XCTUnwrap(studio.commandAgent)
                    guard result.state == .completed, result.confirmation == nil,
                        ids.insert(result.id).inserted
                    else { throw UserIssue("Expected a completed scroll. \(result.summary)") }
                    try verify(result, on: destination, in: studio, completed: count)
                    try Data().write(to: root.appending(path: "done-\(index)"))
                }
                XCTAssertEqual(approvals.count, 5)
                try await wait(studio, peer, for: "independent Chrome witness") { !peer.isRunning }
                XCTAssertEqual(peer.terminationStatus, 0)
            } catch {
                await close()
                throw error
            }
            await close()
        }
    }
#endif
