#if ORBIT_ENGINE_TEST
    import Foundation
    import OrbitCore
    @testable import OrbitIPC
    import XCTest

    /// Build explicitly with -Xswiftc -DORBIT_ENGINE_TEST after bootstrapping Python.
    @MainActor final class EngineIntegrationTests: XCTestCase {
        func testSupervisorLifecycle() async throws {
            let scratch = URL(fileURLWithPath: "/private/tmp/orbit-xct-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: scratch, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            let config = EngineConfiguration.local(testDirectory: scratch)
            let event = expectation(description: "At least one engine notification")
            event.assertForOverFulfill = false
            let client = EngineClient { message in
                if case .snapshot = message { event.fulfill() }
            }
            do {
                let initial = try await client.start(config)
                XCTAssertFalse(initial.stopped)
                try await client.health()
                try await client.configure(limit: 2, retention: 7)
                let id = try await client.create(Start(goal: "Search for Orbit"))
                await fulfillment(of: [event], timeout: 3)
                var view = try await client.snapshot()
                for _ in 0..<120 where view.tasks.first?.state.isTerminal != true {
                    try await Task.sleep(for: .milliseconds(100))
                    view = try await client.snapshot()
                }
                XCTAssertEqual(view.tasks.first?.id, id)
                XCTAssertEqual(
                    view.tasks.first?.state, .completed, view.tasks.first?.summary ?? "No task")
                XCTAssertNotNil(view.tasks.first?.preview)
                try await client.control(.stop)
                let stopped = try await client.snapshot()
                XCTAssertTrue(stopped.stopped)
                try await client.control(.resetStop)
                let armed = try await client.snapshot()
                XCTAssertFalse(armed.stopped)
                await client.shutdown()
            } catch {
                await client.shutdown()
                throw error
            }
            for _ in 0..<100 where FileManager.default.fileExists(atPath: config.socketPath) {
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: config.socketPath))
            try FileManager.default.removeItem(at: scratch)
        }
    }
#endif
