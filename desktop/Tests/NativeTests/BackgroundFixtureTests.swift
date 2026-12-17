#if ORBIT_NATIVE_FIXTURE_TEST
    import AppKit
    import ApplicationServices
    import OrbitCore
    import XCTest

    @testable import OrbitAccessibility

    /// An opt-in, unpackaged AX check. Inspect only the child process started
    /// by this test. Do not activate an app, acquire input focus or capture pixels.
    @MainActor final class BackgroundFixtureTests: XCTestCase {
        func testBackgroundTypingAndButtonThroughAccessibility() async throws {
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let app = root.appending(path: "build/OrbitFixture.app")
            let identifier = "org.orbit.fixture"
            let bundle = try XCTUnwrap(Bundle(url: app))
            guard bundle.bundleIdentifier == identifier,
                let executable = bundle.executableURL,
                executable.lastPathComponent == "OrbitFixture",
                executable.resolvingSymlinksInPath().path == executable.path,
                NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
            else { throw UserIssue("Build the isolated fixture and close other fixture copies.") }
            var target = NativeTarget(bundle: identifier, application: app)
            let gate = NativeGate(
                mode: .background, readOnly: false, allowVisual: false, ttl: 20, connected: { true })
            defer { gate.cancel(revoke: true) }
            guard AXIsProcessTrusted() else {
                let denied = NativeSession(target, gate: gate) { _, _ in XCTFail("Unexpected overlay") }
                do {
                    _ = try await denied.observe(shareImage: false)
                    return XCTFail("The native session did not reject missing Accessibility.")
                } catch let error as UserIssue {
                    XCTAssertTrue(error.message.contains("Accessibility"))
                }
                throw XCTSkip("Accessibility unavailable to this test process. No prompt was issued.")
            }

            let appProcess = Process()
            appProcess.executableURL = executable
            appProcess.environment = ["PATH": "/usr/bin:/bin"]
            // Keep the private fixture pipe open solely as a read-only
            // independent witness. The two writes must use actual AX.
            let input = Pipe()
            let output = Pipe()
            appProcess.standardInput = input
            appProcess.standardOutput = output
            appProcess.arguments = ["--fixture-api", "-ApplePersistenceIgnoreState", "YES"]
            try appProcess.run()
            defer {
                try? input.fileHandleForWriting.close()
                try? output.fileHandleForReading.close()
                if appProcess.isRunning { appProcess.terminate() }
            }
            for _ in 0..<100 where target.window == nil && appProcess.isRunning {
                try await Task.sleep(for: .milliseconds(50))
                guard try target.process()?.processIdentifier == appProcess.processIdentifier else {
                    continue
                }
                let windows = try await target.choices()
                if windows.count == 1, windows.first?.owner == appProcess.processIdentifier {
                    target.window = windows.first
                }
            }
            guard target.window != nil else { throw UserIssue("Fixture window unavailable.") }
            let session = NativeSession(target, gate: gate) { _, _ in XCTFail("Unexpected overlay") }
            let initial = try await session.observe(shareImage: false)
            let field = try XCTUnwrap(
                initial.elements.first {
                    $0.role == kAXTextFieldRole && $0.text == "Search" && !$0.sensitive
                })
            let typed = try await perform(.type, on: field, value: "Aurora", in: session, from: initial)
            XCTAssertTrue(typed.elements.contains { $0.id == field.id && $0.text.contains("Aurora") })
            let button = try XCTUnwrap(
                typed.elements.first {
                    $0.role == kAXButtonRole && $0.text == "Run search"
                })
            let result = try await perform(.click, on: button, value: nil, in: session, from: typed)
            XCTAssertTrue(result.elements.contains { $0.text.contains("Results for Aurora") })
            for view in [initial, typed, result] {
                XCTAssertNil(view.image)
                XCTAssertEqual(view.source, "accessibility")
                XCTAssertFalse(view.elements.contains { $0.text.contains("dummy-fixture-only") })
            }
            // The fixture refuses to return a view if it ever became active.
            try input.fileHandleForWriting.write(contentsOf: Data("{\"operation\":\"observe\"}\n".utf8))
            try input.fileHandleForWriting.close()
            for _ in 0..<60 where appProcess.isRunning {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard !appProcess.isRunning else { throw UserIssue("Fixture did not stop.") }
            XCTAssertEqual(appProcess.terminationStatus, 0)
            let data = try XCTUnwrap(output.fileHandleForReading.readToEnd())
            let state = try Wire.decode(JSONValue.self, data)
            XCTAssertTrue(state["elements"]?.formatted.contains("Results for Aurora") == true)
        }

        private func perform(
            _ verb: Action.Verb, on element: Element, value: String?,
            in session: NativeSession, from view: RawView
        ) async throws -> RawView {
            var payload: [String: Any] = [
                "action": verb.rawValue, "observation_id": UUID().uuidString,
                "target": ["type": "element", "id": element.id],
                "expected_result": "Fixture state changed",
            ]
            payload["value"] = value
            let action = try Wire.decode(Action.self, JSONSerialization.data(withJSONObject: payload))
            let nonce = String(repeating: verb == .type ? "a" : "b", count: 48)
            session.gate.permitOneAction(
                Confirmation(
                    nonce: nonce, description: element.text, verb: verb,
                    expiresAt: Date().timeIntervalSince1970 + 10))
            let receipt = try await session.perform(
                action, generation: view.generation, fingerprint: view.fingerprint,
                approvalNonce: nonce, explicitMasks: false)
            guard receipt.verified == .verified else { throw UserIssue(receipt.detail) }
            return try await session.observe(shareImage: false)
        }
    }
#endif
