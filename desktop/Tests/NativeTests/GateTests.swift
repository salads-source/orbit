import Foundation
import OrbitCore
import XCTest
import os

@testable import OrbitAccessibility

final class GateTests: XCTestCase {
    func testApprovalIsSingleUseAndInterruptionInvalidatesPendingInput() throws {
        let gate = NativeGate(
            mode: .companion, readOnly: false, allowVisual: true, ttl: 60, connected: { true })
        XCTAssertThrowsError(try gate.begin(.click))
        gate.permitOneAction()
        let epoch = try gate.begin(.click)
        XCTAssertThrowsError(try gate.begin(.click))
        try gate.check(epoch)
        gate.cancel()
        XCTAssertFalse(gate.active)
        gate.resume()
        XCTAssertTrue(gate.active)
        XCTAssertThrowsError(try gate.check(epoch))
        XCTAssertThrowsError(try gate.begin(.click))
        gate.cancel(revoke: true)
        gate.resume()
        gate.permitOneAction()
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
            strict.permitOneAction()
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
