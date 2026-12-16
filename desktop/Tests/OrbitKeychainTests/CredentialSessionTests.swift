import Foundation
import OrbitCore
import XCTest

@testable import OrbitKeychain

private actor TestStore: CredentialStore {
    private var values: [String: String] = [:]
    private(set) var reads = 0
    private var blocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func suspendReads() { blocked = true }
    func releaseReads() {
        blocked = false
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }

    func get(_ account: String) async throws -> String? {
        reads += 1
        let result = values[account]
        if blocked { await withCheckedContinuation { waiters.append($0) } }
        return result
    }

    func save(_ key: String, account: String) { values[account] = key }
    func remove(account: String?) {
        if let account { values[account] = nil } else { values.removeAll() }
    }
}

@MainActor private final class TestClock {
    private var instant = ContinuousClock.now
    private var waits = [UUID: CheckedContinuation<Void, Never>]()

    var clock: CredentialClock {
        CredentialClock(
            now: { self.instant },
            sleep: { deadline in
                while self.instant < deadline {
                    try Task.checkCancellation()
                    let id = UUID()
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { self.waits[id] = $0 }
                    } onCancel: {
                        Task { @MainActor in self.waits.removeValue(forKey: id)?.resume() }
                    }
                }
            })
    }

    func advance(_ seconds: Int) {
        instant = instant.advanced(by: .seconds(seconds))
        for wait in waits.values { wait.resume() }
        waits.removeAll()
    }
}

@MainActor final class CredentialSessionTests: XCTestCase {
    func testDisabledByDefaultAndMissingItemsAreNeverCached() async throws {
        let store = TestStore()
        let access = CredentialSession(store: store)
        XCTAssertFalse(access.reuseEnabled)
        await store.save("synthetic", account: "A")
        for _ in 0..<2 { _ = try await access.get("A") }
        XCTAssertEqual(access.retainedCount, 0)
        access.reuseEnabled = true
        let missing = try await access.get("B")
        XCTAssertNil(missing)
        await store.save("new", account: "B")
        let added = try await access.get("B")
        XCTAssertEqual(added, "new")
        let count = await store.reads
        XCTAssertEqual(count, 4)
        access.lock()
    }

    func testFixedWindowPurgesWithoutAnotherReadAndKeepsDestinationsSeparate() async throws {
        let clock = TestClock()
        let store = TestStore()
        let access = CredentialSession(store: store, clock: clock.clock)
        var profile = Profile()
        profile.endpoint = "https://first.invalid/v1"
        let a = profile.account(.compatible)
        let b = profile.account(.openai)
        profile.endpoint = "https://second.invalid/v1"
        let c = profile.account(.compatible)
        await store.save("synthetic-A", account: a)
        await store.save("synthetic-B", account: b)
        access.reuseEnabled = true
        let first = try await access.get(a)
        clock.advance(599)
        let last = try await access.get(a)
        let second = try await access.get(b)
        let different = try await access.get(c)
        XCTAssertEqual(first, last)
        XCTAssertEqual(second, "synthetic-B")
        XCTAssertNil(different)
        XCTAssertEqual(access.retainedCount, 2)
        let count = await store.reads
        XCTAssertEqual(count, 3)
        clock.advance(1)
        for _ in 0..<100 where access.retainedCount != 0 { await Task.yield() }
        XCTAssertEqual(access.retainedCount, 0, "Expiration must not need a later task")
        _ = try await access.get(a)
        let after = await store.reads
        XCTAssertEqual(after, 4)
        access.lock()
    }

    func testDisableSaveAndRemoveInvalidateExistingCopies() async throws {
        let store = TestStore()
        let access = CredentialSession(store: store)
        access.reuseEnabled = true
        try await access.save("first", account: "A")
        _ = try await access.get("A")
        access.reuseEnabled = false
        XCTAssertEqual(access.retainedCount, 0)
        access.reuseEnabled = true
        _ = try await access.get("A")
        try await access.save("second", account: "A")
        XCTAssertEqual(access.retainedCount, 0)
        let current = try await access.get("A")
        XCTAssertEqual(current, "second")
        try await access.remove(account: "A")
        XCTAssertEqual(access.retainedCount, 0)
        let missing = try await access.get("A")
        XCTAssertNil(missing)
        access.lock()
    }

    func testOverlappingReadsShareOnlyWithConsentAndSurviveOneCancelledCaller() async throws {
        for enabled in [true, false] {
            let store = TestStore()
            await store.save("synthetic", account: "A")
            await store.suspendReads()
            let access = CredentialSession(store: store)
            access.reuseEnabled = enabled
            let first = Task { try await access.get("A") }
            for _ in 0..<100 where await store.reads == 0 { await Task.yield() }
            let second = Task { try await access.get("A") }
            for _ in 0..<40 { await Task.yield() }
            let count = await store.reads
            XCTAssertEqual(count, enabled ? 1 : 2)
            first.cancel()
            await store.releaseReads()
            do {
                _ = try await first.value
                XCTFail("Cancelled caller got a credential")
            } catch is CancellationError {}
            let result = try await second.value
            XCTAssertEqual(result, "synthetic")
            let total = await store.reads
            XCTAssertEqual(total, count)
            access.lock()
        }
    }

    func testWithdrawalDuringAnOpenPromptRejectsLateResultEvenIfReenabled() async throws {
        for enabled in [true, false] {
            let store = TestStore()
            await store.save("synthetic", account: "A")
            await store.suspendReads()
            let access = CredentialSession(store: store)
            access.reuseEnabled = enabled
            let pending = Task { try await access.get("A") }
            for _ in 0..<100 where await store.reads == 0 { await Task.yield() }
            let started = await store.reads
            XCTAssertEqual(started, 1)
            access.lock()
            access.reuseEnabled = true
            await store.releaseReads()
            do {
                _ = try await pending.value
                XCTFail("An old authorization survived withdrawal")
            } catch is CancellationError {}
            XCTAssertEqual(access.retainedCount, 0)
            _ = try await access.get("A")
            let count = await store.reads
            XCTAssertEqual(count, 2)
            access.lock()
        }
    }
}
