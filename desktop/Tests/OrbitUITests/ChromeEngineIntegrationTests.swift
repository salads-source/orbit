#if ORBIT_ENGINE_TEST
    import Foundation
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    /// Submit a real background instruction through the same Studio used by the
    /// command panel. The child fixture's other Chrome window stays active.
    @MainActor final class ChromeEngineIntegrationTests: XCTestCase {
        func testDesktopToAssignedChrome() async throws {
            let scratch = URL(fileURLWithPath: "/private/tmp/orbit-chrome-xct-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let studio = Studio(testDirectory: scratch)
            let peer = Process()
            let control = Pipe()
            func cleanup() async {
                try? control.fileHandleForWriting.close()
                await studio.shutdown()
                if peer.isRunning { peer.terminate() }
                for _ in 0..<80 where peer.isRunning {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                if !peer.isRunning { try? FileManager.default.removeItem(at: scratch) }
            }
            do {
                await studio.connect()
                guard studio.connection == .online else { throw UserIssue("Unable to start test child") }
                let script = studio.config.projectRoot.appendingPathComponent(
                    "engine/tests/desktop_chrome.py")
                peer.executableURL = studio.config.python
                peer.arguments = ["-I", "-B", script.path, scratch.path]
                peer.standardInput = control
                try peer.run()
                let ready = scratch.appendingPathComponent("ready").path
                for _ in 0..<400 where peer.isRunning {
                    if FileManager.default.fileExists(atPath: ready)
                        && studio.snapshot.bindings.count == 1
                    {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTAssertTrue(FileManager.default.fileExists(atPath: ready))
                let tab = try XCTUnwrap(studio.snapshot.bindings.first)
                guard tab.origin == "https://desk.orbit.invalid" else {
                    throw UserIssue("Expected synthetic origin")
                }
                studio.selectTarget(tab.target)
                studio.mode = .background
                studio.verifyText = "Message read"
                studio.draft = "Click Mark as read"
                studio.submit()
                for _ in 0..<180 where studio.commandAgent?.confirmation == nil && studio.problem == nil
                {
                    try await Task.sleep(for: .milliseconds(50))
                }
                let proposal = try XCTUnwrap(studio.commandAgent, studio.problem ?? "No proposal")
                let consent = try XCTUnwrap(proposal.confirmation, proposal.summary)
                XCTAssertTrue(consent.description.contains(tab.origin))
                XCTAssertTrue(consent.description.contains("Mark as read"))
                XCTAssertFalse(String(describing: proposal.preview).contains("TAB-B-PRIVATE"))
                guard proposal.target == tab.target, proposal.provider == "mock",
                    proposal.mode == .background
                else {
                    throw UserIssue("Unrecognised assignment")
                }
                studio.decide(proposal, allow: true)
                for _ in 0..<180
                where studio.commandAgent?.state.isTerminal != true && studio.problem == nil {
                    try await Task.sleep(for: .milliseconds(50))
                }
                let result = try XCTUnwrap(studio.commandAgent)
                XCTAssertEqual(result.state, .completed, studio.problem ?? result.summary)
                XCTAssertEqual(result.history, ["click · VERIFIED"])
                XCTAssertTrue(String(describing: result.preview).contains("Message read"))
                XCTAssertFalse(String(describing: result.preview).contains("TAB-B-PRIVATE"))
                studio.preferences.excludedApps.insert("com.google.Chrome")
                XCTAssertThrowsError(try studio.scope(tab.target))
                for _ in 0..<60 where studio.commandAgent?.preview != nil {
                    try await Task.sleep(for: .milliseconds(50))
                }
                let retired = try XCTUnwrap(studio.commandAgent)
                XCTAssertEqual(retired.id, result.id)
                XCTAssertTrue(retired.history.isEmpty)
                XCTAssertNil(retired.preview)
                XCTAssertEqual(retired.state, .completed)
                try control.fileHandleForWriting.write(contentsOf: Data("1".utf8))
                for _ in 0..<120 where peer.isRunning { try await Task.sleep(for: .milliseconds(50)) }
                guard !peer.isRunning else { throw UserIssue("Browser did not exit") }
                XCTAssertEqual(peer.terminationStatus, 0)
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }
    }
#endif
