import Darwin
import Foundation
import OrbitCore
import XCTest

@testable import OrbitIPC

@MainActor
final class ProtocolTests: XCTestCase {
    private func pair() throws -> (UnixTransport, UnixTransport) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw IPCError.offline }
        return (UnixTransport(connected: fds[0]), UnixTransport(connected: fds[1]))
    }

    private func connect(_ client: EngineClient, _ socket: UnixTransport, _ peer: UnixTransport)
        async throws
    {
        async let start: Void = client.attach(socket, token: "synthetic")
        let data = try await peer.read()
        let payload = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(payload["method"], .string("hello"))
        XCTAssertEqual(payload["params"]?["token"], .string("synthetic"))
        try peer.submit(Data("{\"id\":1,\"jsonrpc\":\"2.0\",\"result\":{\"version\":1}}\n".utf8))
        try await start
    }

    func testRandomTokenShape() throws {
        let token = try EngineConfiguration.randomToken()
        XCTAssertEqual(token.count, 64)
        XCTAssertNotEqual(token, try EngineConfiguration.randomToken())
        XCTAssertTrue(token.allSatisfy(\.isHexDigit))
    }

    func testChunkedLinesAndLimit() throws {
        var parser = Lines()
        XCTAssertEqual(try parser.parse(Data("abc".utf8)), [])
        XCTAssertEqual(try parser.parse(Data("d\ne\nf".utf8)), [Data("abcd".utf8), Data("e".utf8)])
        XCTAssertThrowsError(try parser.parse(Data(repeating: 97, count: Brand.maxFrame)))
        XCTAssertThrowsError(try LinesProbe.parseEmpty())
    }

    func testPushAndPendingCallFailClosedOnDisconnect() async throws {
        let (socket, peer) = try pair()
        defer { peer.close() }
        let disconnected = expectation(description: "Disconnected")
        let update = expectation(description: "Received native cancel")
        let client = EngineClient { event in
            switch event {
            case .disconnected: disconnected.fulfill()
            case .cancelNative(let id, let willResume):
                XCTAssertFalse(willResume)
                XCTAssertEqual(id, "a")
                update.fulfill()
            default: XCTFail("Unexpected notification")
            }
        }
        try await connect(client, socket, peer)
        async let flight: Void = client.health()
        _ = try await peer.read()
        try peer.submit(
            Data(
                "{\"method\":\"native.cancel\",\"params\":{\"task_id\":\"a\"},\"jsonrpc\":\"2.0\"}\n"
                    .utf8))
        await fulfillment(of: [update], timeout: 1)
        peer.close()
        do { try await flight; XCTFail("Accepted after disconnect") } catch {
            XCTAssertEqual(error as? IPCError, .offline)
        }
        await fulfillment(of: [disconnected], timeout: 1)
        do { try await client.control(.resetStop); XCTFail("Dispatch while offline") } catch {
            XCTAssertEqual(error as? IPCError, .offline)
        }
    }

    func testTimeoutThenLateResponseCannotFulfilAnotherRequest() async throws {
        let (socket, peer) = try pair()
        defer { peer.close() }
        let client = EngineClient { _ in }
        try await connect(client, socket, peer)
        do {
            _ = try await client.call("probe", Empty(), as: Empty.self, timeout: .milliseconds(25))
            XCTFail("Expected a timeout")
        } catch { XCTAssertEqual(error as? IPCError, .timedOut) }
        _ = try await peer.read()
        async let check: Void = client.health()
        _ = try await peer.read()
        try peer.submit(
            Data(
                """
                {"jsonrpc":"2.0","id":2,"result":{}}
                {"jsonrpc":"2.0","id":3,"error":{"code":42,"message":"Rejected"}}

                """.utf8))
        do { try await check; XCTFail("Late response matched a newer request") } catch {
            XCTAssertEqual(error as? IPCError, .rejected(42, "Rejected"))
        }
    }

    func testRejectedBeforeHandshake() async throws {
        let client = EngineClient { _ in }
        do { try await client.health(); XCTFail("Dispatched prior to handshake") } catch {
            XCTAssertEqual(error as? IPCError, .offline)
        }
    }
}

private enum LinesProbe {
    static func parseEmpty() throws -> [Data] {
        var lines = Lines()
        return try lines.parse(Data([10]))
    }
}
