import Foundation
import OrbitCore
import XCTest
import os

@testable import OrbitAccessibility

final class GateTests: XCTestCase {
    private let nonce = String(repeating: "a", count: 48)
    private func approval(_ expires: Double = Date().timeIntervalSince1970 + 90) -> Confirmation {
        Confirmation(nonce: nonce, description: "Test button", verb: .click, expiresAt: expires)
    }

    func testReviewMustMatchNonceVerbAndExpiry() throws {
        let gate = NativeGate(
            mode: .companion, readOnly: false, allowVisual: true, ttl: 60, connected: { true })
        gate.permitOneAction(approval())
        XCTAssertThrowsError(try gate.begin(.click, nonce: String(repeating: "b", count: 48)))
        XCTAssertThrowsError(try gate.begin(.click, nonce: nonce))
        gate.permitOneAction(approval())
        XCTAssertThrowsError(try gate.begin(.type, nonce: nonce))
        gate.permitOneAction(approval(1))
        XCTAssertThrowsError(try gate.begin(.click, nonce: nonce))
        gate.permitOneAction(approval())
        _ = try gate.begin()  // A fresh observation is required before dispatch.
        let active = try gate.begin(.click, nonce: nonce)
        _ = try gate.begin()
        XCTAssertThrowsError(try gate.check(active))
    }
    func testApprovalIsSingleUseAndInterruptionInvalidatesPendingInput() throws {
        let gate = NativeGate(
            mode: .companion, readOnly: false, allowVisual: true, ttl: 60, connected: { true })
        XCTAssertThrowsError(try gate.begin(.click))
        gate.permitOneAction(approval())
        let epoch = try gate.begin(.click, nonce: nonce)
        try gate.check(epoch)
        XCTAssertThrowsError(try gate.begin(.click, nonce: nonce))
        gate.cancel()
        XCTAssertFalse(gate.active)
        gate.resume()
        XCTAssertTrue(gate.active)
        XCTAssertThrowsError(try gate.check(epoch))
        XCTAssertThrowsError(try gate.begin(.click))
        gate.cancel(revoke: true)
        gate.resume()
        gate.permitOneAction(approval())
        XCTAssertThrowsError(try gate.begin(.read))
    }

    func testModesAndIPCLossFailClosed() throws {
        let availability = OSAllocatedUnfairLock(initialState: true)
        let gate = NativeGate(
            mode: .background, readOnly: false, allowVisual: true, ttl: 60,
            connected: { availability.withLock { $0 } })
        XCTAssertFalse(gate.allowVisual)
        let epoch = try gate.begin()
        availability.withLock { $0 = false }
        XCTAssertThrowsError(try gate.check(epoch))
        for mode in [Mode.guide, .dryRun, .autonomous] {
            let strict = NativeGate(
                mode: mode, readOnly: false, allowVisual: true, ttl: 60, connected: { true })
            strict.permitOneAction(approval())
            XCTAssertThrowsError(try strict.begin(.openApplication))
            XCTAssertFalse(strict.allowVisual)
        }
    }

    func testShortcutsAreAllowlisted() {
        XCTAssertNotNil(PointInput.shortcut("cmd++"))
        XCTAssertNotNil(PointInput.shortcut("ArrowUp"))
        XCTAssertNil(PointInput.shortcut("cmd+v"))
        XCTAssertNil(PointInput.shortcut("cmd+w"))
        XCTAssertNil(PointInput.shortcut("untrusted arbitrary text"))
    }
}
