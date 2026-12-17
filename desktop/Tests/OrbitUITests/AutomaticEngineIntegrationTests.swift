#if ORBIT_ENGINE_TEST
    import Foundation
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    /// Swift entry → child engine → native messaging → extension → fixture,
    /// followed by a fresh isolated Playwright workspace in the same session.
    @MainActor final class AutomaticEngineIntegrationTests: XCTestCase {
        private func wait(_ studio: Studio, _ step: String, _ condition: () -> Bool) async throws {
            for _ in 0..<400 {
                if let problem = studio.problem { throw UserIssue(step + " · " + problem) }
                if condition() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw UserIssue("Timeout · \(step) · \(studio.commandAgent?.summary ?? "no active task")")
        }

        private func click(_ studio: Studio, expected: String, mode: Mode, ready: Bool = false)
            async throws -> Agent
        {
            try await wait(studio, "click review") { studio.commandAgent?.confirmation != nil }
            let task = try XCTUnwrap(studio.commandAgent)
            let prompt = try XCTUnwrap(task.confirmation)
            XCTAssertEqual(task.mode, mode)
            XCTAssertEqual(task.provider, "mock")
            XCTAssertEqual(prompt.verb.rawValue, "click")
            XCTAssertTrue(prompt.description.contains(expected), prompt.description)
            XCTAssertFalse(String(describing: task.preview).contains("OTHER-WINDOW-PRIVATE"))
            studio.decide(task, allow: true)
            try await wait(studio, "completion") {
                studio.commandAgent?.state.isTerminal == true
                    || (ready && studio.commandAgent?.awaitingInstruction == true)
            }
            let result = try XCTUnwrap(studio.commandAgent)
            XCTAssertEqual(result.id, task.id)
            XCTAssertEqual(result.state, ready ? .waitingForUser : .completed, result.summary)
            XCTAssertEqual(result.history.last, "click · VERIFIED")
            XCTAssertFalse(String(describing: result.preview).contains("OTHER-WINDOW-PRIVATE"))
            XCTAssertEqual(studio.target, "automatic")
            return result
        }

        func testAutomaticCurrentNewTabAndPrivateWeb() async throws {
            let root = URL(fileURLWithPath: "/private/tmp/orbit-auto-xct-\(UUID().uuidString)")
            let files = FileManager.default
            try files.createDirectory(
                at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let studio = Studio(testDirectory: root)
            let peer = Process()
            func close() async {
                if peer.isRunning { peer.terminate() }
                await studio.shutdown()
                for _ in 0..<80 where peer.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
                if !peer.isRunning { try? files.removeItem(at: root) }
            }
            do {
                await studio.connect()
                guard studio.connection == .online else { throw UserIssue("No private engine.") }
                let helper = studio.config.projectRoot.appending(
                    path: "engine/tests/desktop_automatic.py")
                peer.executableURL = studio.config.python
                peer.arguments = ["-I", "-B", helper.path, root.path]
                try peer.run()
                let ready = root.appending(path: "ready")
                try await wait(studio, "one-time Chrome setup") {
                    !peer.isRunning
                        || (files.fileExists(atPath: ready.path) && studio.snapshot.browserConnected
                            && studio.snapshot.browserStatus?.openSites == true)
                }
                XCTAssertEqual(studio.snapshot.browserStatus?.profiles, 1)
                struct Manifest: Decodable { let version: String }
                let manifest = try JSONDecoder().decode(
                    Manifest.self,
                    from: Data(
                        contentsOf: studio.config.projectRoot.appending(path: "extension/manifest.json"))
                )
                XCTAssertEqual(studio.snapshot.browserStatus?.extensionVersion, manifest.version)
                XCTAssertEqual(studio.snapshot.browserStatus?.current, true)
                let url = try String(contentsOf: ready, encoding: .utf8)
                let origin = try XCTUnwrap(Studio.webOrigin(url))
                guard origin.hasPrefix("http://127.0.0.1:") else {
                    throw UserIssue("Unexpected test address")
                }
                studio.preferences.onboarded = true
                studio.preferences.startMode = .background
                studio.preferences.sites = ["https://desk.orbit.invalid", origin]
                studio.newAgent()
                XCTAssertTrue(studio.snapshot.bindings.isEmpty)
                studio.environment.foreground = {
                    CommandApp(
                        name: "Synthetic Chrome", bundle: "com.google.Chrome",
                        url: root.appending(path: "Test.app"), pid: 42)
                }
                studio.testTranscript("Click Mark as read", final: false)
                XCTAssertFalse(studio.launching)
                XCTAssertNil(studio.activeCommand)
                studio.testTranscript("Click Mark as read", final: true)
                try await wait(studio, "first pinned task") { studio.commandAgent?.confirmation != nil }
                try Data().write(to: root.appending(path: "bound"))
                try await wait(studio, "separate window") {
                    files.fileExists(atPath: root.appending(path: "switched").path)
                }
                studio.foregroundChanged()
                // Later commands must resolve entirely from the requested
                // destination. Any attempt to inspect the front app fails.
                studio.environment.foreground = {
                    XCTFail("Unexpected foreground lookup")
                    throw UserIssue("Do not look at the front app for named websites.")
                }
                let first = try await click(studio, expected: "Mark as read", mode: .background)
                XCTAssertEqual(studio.currentTab(for: first)?.origin, "https://desk.orbit.invalid")
                studio.preferences.openSitesInChrome = true
                studio.draft = "Hey, can you open \(url) and click Mark as read"
                studio.submit()
                let second = try await click(studio, expected: "Mark as read", mode: .background)
                XCTAssertNotEqual(first.target, second.target)
                XCTAssertEqual(studio.currentTab(for: second)?.origin, origin)
                studio.testTranscript("Then click Load messages", final: true)
                let third = try await click(studio, expected: "Load messages", mode: .background)
                XCTAssertEqual(third.target, second.target)
                XCTAssertNotEqual(third.id, second.id)
                XCTAssertEqual(studio.snapshot.bindings.count, 2)
                studio.preferences.openSitesInChrome = false
                studio.draft = "Open \(url)"
                studio.submit()
                try await wait(studio, "private workspace ready") {
                    studio.commandAgent?.awaitingInstruction == true
                }
                let held = try XCTUnwrap(studio.commandAgent)
                XCTAssertEqual(held.target, "web")
                XCTAssertEqual(held.metrics["llm_calls"]?.double, 0)
                studio.testTranscript("Then click Mark as read", final: true)
                let fourth = try await click(
                    studio, expected: "Mark as read", mode: .autonomous, ready: true)
                XCTAssertEqual(fourth.id, held.id)
                // The Ready label is a visible routing commitment. No need
                // to say "then" or assign a target on each subsequent turn.
                studio.draft = "Click Load messages"
                studio.submit()
                let fifth = try await click(
                    studio, expected: "Load messages", mode: .autonomous, ready: true)
                XCTAssertEqual(fifth.id, held.id)
                XCTAssertEqual(fifth.history.suffix(2), ["click · VERIFIED", "click · VERIFIED"])
                studio.control(.finishWorkspace, fifth.id)
                try await wait(studio, "private workspace released") {
                    studio.commandAgent?.state == .completed && studio.readyWorkspace == nil
                }
                XCTAssertEqual(studio.snapshot.bindings.count, 2)
                try Data().write(to: root.appending(path: "finish"))
                try await wait(studio, "independent Chrome witness") { !peer.isRunning }
                XCTAssertEqual(peer.terminationStatus, 0)
            } catch {
                await close()
                throw error
            }
            await close()
        }
    }
#endif
