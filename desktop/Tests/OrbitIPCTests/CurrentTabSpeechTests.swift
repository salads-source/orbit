import Darwin
import Foundation
import OrbitCore
import XCTest

@testable import OrbitIPC

@MainActor final class CurrentTabSpeechTests: XCTestCase {
    func testGestureCarriesExactTimestampAndOrdinarySelectionOmitsIt() async throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw IPCError.offline }
        let socket = UnixTransport(connected: fds[0])
        let peer = UnixTransport(connected: fds[1])
        let deadline = Task {
            try await Task.sleep(for: .seconds(3))
            peer.close()
        }
        defer { deadline.cancel(); peer.close() }
        let client = EngineClient { _ in }
        async let hello: Void = client.attach(socket, token: "synthetic")
        _ = try await peer.read()
        try peer.submit(Data("{\"id\":1,\"jsonrpc\":\"2.0\",\"result\":{\"version\":1}}\n".utf8))
        try await hello
        let origin = "https://fixture.test"
        let speech: Int64 = 1_800_000_000_097
        let starts: [Int64?] = [speech, nil]
        for (index, start) in starts.enumerated() {
            let gesture = UUID().uuidString.lowercased()
            async let selection = client.currentTab(
                allowedOrigins: [origin], selectionID: gesture, unchangedSinceMs: start)
            let request = try JSONDecoder().decode(JSONValue.self, from: await peer.read())
            XCTAssertEqual(request["method"], .string("current_tab"))
            XCTAssertEqual(request["params"]?["selection_id"], .string(gesture))
            XCTAssertEqual(request["params"]?["unchanged_since_ms"], start.map { .int(Int($0)) })
            XCTAssertNil(request["params"]?["open_url"])
            try peer.submit(
                Data(
                    """
                    {"id":\(index + 2),"jsonrpc":"2.0","result":{"id":"binding","tab_id":3,"window_id":4,"origin":"\(origin)","created":false}}

                    """.utf8))
            let result = try await selection
            XCTAssertEqual(result.binding.origin, origin)
        }
    }

    func testSpeechIntervalNeverOpensANewSite() async {
        let client = EngineClient { _ in }
        do {
            _ = try await client.currentTab(
                allowedOrigins: ["https://fixture.test"], openURL: "https://fixture.test",
                selectionID: UUID().uuidString.lowercased(), unchangedSinceMs: 1_800_000_000_097)
            XCTFail("The speech timestamp cannot grant a new destination.")
        } catch {
            XCTAssertEqual(error as? IPCError, .badFrame)
        }
    }
}
