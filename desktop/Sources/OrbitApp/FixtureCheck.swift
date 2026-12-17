import AppKit
import OrbitCore
import OrbitUI

@MainActor extension OrbitApp {
    func checkFixture(_ temporary: URL) async {
        #if DEBUG
            guard AXIsProcessTrusted() else {
                print(
                    "SKIP · Accessibility has not been granted to Orbit. No permission prompt was issued."
                )
                exit(77)
            }
            let fixture = checkRoot.appendingPathComponent("build/OrbitFixture.app")
            let bundle = "org.orbit.fixture"
            guard studio.isTesting, Bundle(url: fixture)?.bundleIdentifier == bundle,
                NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty
            else {
                print("Build the fixture first and close any existing fixture windows.")
                exit(1)
            }
            var code: Int32 = 1
            var launched: NSRunningApplication?
            do {
                try FileManager.default.createDirectory(
                    at: temporary, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
                await studio.connect()
                guard studio.connection == .online else {
                    throw UserIssue(studio.problem ?? "No engine")
                }
                try studio.useFixtureCommands()
                _ = try await fixtureStep("Open OrbitFixture", expected: "Open application")
                launched = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
                    .first { $0.bundleURL?.standardizedFileURL == fixture.standardizedFileURL }
                guard launched != nil else { throw UserIssue("No fixture application appeared.") }
                _ = try await fixtureStep(
                    "In OrbitFixture, Type Nebula in Search", expected: "Type Nebula in Search")
                _ = try await fixtureStep(
                    "In OrbitFixture, Click Run search", expected: "Click Run search")
                let view = try await fixtureStep("In OrbitFixture, Read", expected: "Read")
                guard view.formatted.contains("Results for Nebula"),
                    !view.formatted.contains("dummy-fixture-only")
                else {
                    throw UserIssue("Fixture state did not match the expected result.")
                }
                print(
                    "Cross-process AX check passed. Opened the fixture, typed, clicked and read a verified result."
                )
                code = 0
            } catch {
                print("Cross-process AX check failed: \(error.localizedDescription)")
            }
            _ = launched?.terminate()
            await studio.shutdown()
            for _ in 0..<100 where FileManager.default.fileExists(atPath: studio.config.socketPath) {
                try? await Task.sleep(for: .milliseconds(25))
            }
            try? FileManager.default.removeItem(at: temporary)
            exit(code)
        #else
            print("Use a debug build for the gated synthetic AX test.")
            exit(77)
        #endif
    }

    #if DEBUG
        private func fixtureStep(_ goal: String, expected: String) async throws -> JSONValue {
            let old = studio.activeCommand
            studio.draft = goal
            studio.submit()
            var approved = false
            for _ in 0..<180 {
                try await Task.sleep(for: .milliseconds(100))
                if let issue = studio.problem { throw UserIssue(issue) }
                guard let task = studio.commandAgent, task.id != old else { continue }
                guard task.target == "native:org.orbit.fixture", task.provider == "mock",
                    task.goal == expected, task.mode == .background, studio.isTesting
                else { throw UserIssue("Unexpected task.") }
                if task.confirmation != nil, !approved {
                    approved = true
                    studio.decide(task, allow: true)
                }
                if task.state.isTerminal || task.state == .paused {
                    guard task.state == .completed, let view = task.preview else {
                        throw UserIssue("Fixture action failed. " + task.summary)
                    }
                    return view
                }
            }
            throw UserIssue("The fixture did not finish in time.")
        }
    #endif
}
