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

    func testEmergencyStopHasReservedCapacityAndRejectsLaterStarts() async throws {
        let (socket, peer) = try pair()
        defer { peer.close() }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(3))
            peer.close()
        }
        defer { watchdog.cancel() }
        let client = EngineClient { _ in }
        try await connect(client, socket, peer)
        let calls = (0..<64).map { _ in Task { try await client.health() } }
        var lines = Lines()
        var incoming = [Data]()
        while incoming.count < calls.count {
            incoming.append(contentsOf: try lines.parse(await peer.read()))
        }
        do { try await client.health(); XCTFail("Expected saturated client") } catch {
            XCTAssertEqual(error as? IPCError, .busy)
        }
        async let stop: Void = client.control(.stop)
        let stopPacket = try JSONDecoder().decode(JSONValue.self, from: await peer.read())
        XCTAssertEqual(stopPacket["method"], .string("stop"))
        let id = try XCTUnwrap(stopPacket["id"]?.double)
        try peer.submit(Data("{\"id\":\(Int(id)),\"jsonrpc\":\"2.0\",\"result\":{}}\n".utf8))
        try await stop
        do {
            _ = try await client.create(Start(goal: "Read"))
            XCTFail("Started after emergency stop")
        } catch {
            XCTAssertEqual(error as? IPCError, .rejected(409, "Emergency stop is on."))
        }
        peer.close()
        for call in calls { _ = try? await call.value }
    }

    func testStopPreemptsUnsentFramesAndPreservesPartialFrames() async throws {
        let (socket, peer) = try pair()
        defer { socket.close(); peer.close() }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(3))
            peer.close()
        }
        defer { watchdog.cancel() }
        var packet = Data(repeating: 65, count: Brand.maxFrame - 2)
        packet.append(10)
        let dropped = expectation(description: "Unsent packet removed")
        try socket.submit(packet)
        // The first frame cannot fit in the socket send buffer before the peer reads.
        try await Task.sleep(for: .milliseconds(30))
        try socket.submit(packet) { dropped.fulfill() }
        try socket.submit(Data("stop\n".utf8), emergency: true)
        var lines = Lines()
        var output = [Data]()
        while output.last != Data("stop".utf8) {
            output.append(contentsOf: try lines.parse(await peer.read()))
        }
        await fulfillment(of: [dropped], timeout: 1)
        XCTAssertLessThanOrEqual(output.count, 2)
        if output.count == 2 { XCTAssertEqual(output[0].count, Brand.maxFrame - 2) }
    }

    func testLateRearmCannotOverrideANewerEmergency() async throws {
        let (socket, peer) = try pair()
        defer { peer.close() }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(3))
            peer.close()
        }
        defer { watchdog.cancel() }
        let client = EngineClient { _ in }
        try await connect(client, socket, peer)
        async let first: Void = client.control(.stop)
        _ = try await peer.read()
        try peer.submit(Data("{\"id\":2,\"jsonrpc\":\"2.0\",\"result\":{}}\n".utf8))
        try await first
        async let rearm: Void = client.control(.resetStop)
        _ = try await peer.read()
        async let second: Void = client.control(.stop)
        _ = try await peer.read()
        try peer.submit(Data("{\"id\":4,\"jsonrpc\":\"2.0\",\"result\":{}}\n".utf8))
        try await second
        try peer.submit(Data("{\"id\":3,\"jsonrpc\":\"2.0\",\"result\":{}}\n".utf8))
        do {
            try await rearm
            XCTFail("A late rearm overrode an emergency")
        } catch is CancellationError {}
        do {
            _ = try await client.create(Start(goal: "Read"))
            XCTFail("A stale rearm enabled dispatch")
        } catch {
            XCTAssertEqual(error as? IPCError, .rejected(409, "Emergency stop is on."))
        }
    }

    func testUnacknowledgedStopClosesControlLink() async throws {
        let (socket, peer) = try pair()
        defer { peer.close() }
        let lost = expectation(description: "Unresponsive peer disconnected")
        let client = EngineClient { event in
            if case .disconnected = event { lost.fulfill() }
        }
        try await connect(client, socket, peer)
        let start = ContinuousClock.now
        do {
            try await client.control(.stop)
            XCTFail("Accepted stop without an acknowledgement")
        } catch {
            XCTAssertEqual(error as? IPCError, .timedOut)
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertFalse(client.available)
        await fulfillment(of: [lost], timeout: 1)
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
