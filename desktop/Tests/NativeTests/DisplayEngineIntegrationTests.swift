#if ORBIT_ENGINE_TEST
    import AppKit
    import Foundation
    import OrbitCore
    import OrbitIPC
    import XCTest

    /// The pixels come from a synthetic CGImage. Vision, IPC, the engine and privacy rules are real.
    @MainActor final class DisplayEngineIntegrationTests: XCTestCase {
        private var client: EngineClient?
        private var requests = 0

        func testDisplayReadOnlyThroughNativeRPC() async throws {
            let scratch = URL(fileURLWithPath: "/private/tmp/orbit-display-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let config = EngineConfiguration.local(testDirectory: scratch)
            let raw = try DisplayFixture.sample()
            let agent = EngineClient { [weak self] event in
                guard case .native(let request) = event, let self, let client = self.client else {
                    return
                }
                XCTAssertEqual(request.target, "display:14")
                switch request.operation {
                case .observe:
                    self.requests += 1
                    Task {
                        do { try await client.nativeResult(request, raw) } catch {
                            XCTFail("Display reply rejected")
                        }
                    }
                case .close:
                    Task { try? await client.nativeResult(request, Empty()) }
                default: XCTFail("Unexpected display action")
                }
            }
            client = agent
            do {
                _ = try await agent.start(config)
                var policy = Policy(
                    masks: [Rect(x: 0, y: 300, width: 760, height: 280)], shareImage: true)
                policy.allowedTargets = [raw.target]
                let run = Start(
                    goal: "Read", mode: .guide, target: raw.target, policy: policy, readOnly: true)
                let id = try await agent.create(run)
                var latest = try await agent.snapshot().tasks.first(where: { $0.id == id })
                for _ in 0..<100 where latest?.state.isTerminal != true && latest?.state != .paused {
                    try await Task.sleep(for: .milliseconds(80))
                    latest = try await agent.snapshot().tasks.first(where: { $0.id == id })
                }
                let task = try XCTUnwrap(latest)
                XCTAssertEqual(task.state, .completed, task.summary)
                XCTAssertGreaterThan(requests, 0)
                let view = try XCTUnwrap(task.preview)
                XCTAssertEqual(view["source"]?.string, "display")
                XCTAssertTrue(view["elements"]?.formatted.contains("PUBLIC") == true)
                XCTAssertFalse(view["elements"]?.formatted.contains("HIDDEN") == true)
                let png = try XCTUnwrap(view["image"]?.string)
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(Data(base64Encoded: png))))
                let pixel = try XCTUnwrap(
                    bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh * 4 / 5)?
                        .usingColorSpace(.deviceRGB))
                XCTAssertEqual(pixel.alphaComponent, 1)
                XCTAssertEqual(pixel.redComponent + pixel.greenComponent + pixel.blueComponent, 0)
                await agent.shutdown()
            } catch {
                await agent.shutdown()
                throw error
            }
            client = nil
            for _ in 0..<100 where FileManager.default.fileExists(atPath: config.socketPath) {
                try await Task.sleep(for: .milliseconds(20))
            }
            try FileManager.default.removeItem(at: scratch)
        }
    }
#endif
