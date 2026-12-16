import CoreGraphics
import Foundation
import OrbitCore
import os

/// The UI can invalidate an epoch and release a held mouse button without waiting for the AX actor.
public final class NativeGate: Sendable {
    private struct State {
        var epoch = 0
        var paused = false
        var approved = false
        var revoked = false
        var heldMouse: CGPoint?
    }

    public let mode: Mode
    public let allowVisual: Bool
    public static let eventTag: Int64 = 0x4f52_4249_5443_47
    private let readOnly: Bool
    private let connected: @Sendable () -> Bool
    private let deadline: ContinuousClock.Instant
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(
        mode: Mode, readOnly: Bool, allowVisual: Bool, ttl: Int,
        connected: @escaping @Sendable () -> Bool
    ) {
        self.mode = mode
        self.readOnly = readOnly
        self.allowVisual = allowVisual && mode == .companion
        self.connected = connected
        deadline = ContinuousClock.now.advanced(by: .seconds(ttl))
    }

    public var active: Bool {
        state.withLock { !$0.paused && !$0.revoked } && connected() && ContinuousClock.now < deadline
    }

    public func permitOneAction() {
        state.withLock { current in
            if !current.paused && !current.revoked { current.approved = true }
        }
    }

    public func cancel(revoke: Bool = false) {
        let held = state.withLock { current in
            current.epoch += 1
            current.paused = true
            current.revoked = current.revoked || revoke
            current.approved = false
            let point = current.heldMouse
            current.heldMouse = nil
            return point
        }
        if let held { Self.release(at: held) }
    }

    public func resume() {
        state.withLock { if !$0.revoked { $0.paused = false } }
    }

    func begin(_ verb: Action.Verb? = nil) throws -> Int {
        guard active, !Task.isCancelled else { throw CancellationError() }
        return try state.withLock { current in
            guard !current.paused && !current.revoked else { throw CancellationError() }
            if let verb, verb.mutates {
                guard (mode == .companion || mode == .background), !readOnly, current.approved else {
                    throw UserIssue("A single confirmed action is required.")
                }
                current.approved = false
            }
            return current.epoch
        }
    }

    func check(_ epoch: Int) throws {
        guard active, !Task.isCancelled, state.withLock({ $0.epoch == epoch }) else {
            throw CancellationError()
        }
    }

    func post(_ event: CGEvent, epoch: Int, heldAt: CGPoint? = nil) throws {
        guard mode == .companion, connected(), ContinuousClock.now < deadline else {
            throw CancellationError()
        }
        try state.withLockUnchecked { current in
            guard !current.paused, !current.revoked, current.epoch == epoch, !Task.isCancelled else {
                throw CancellationError()
            }
            event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
            current.heldMouse = heldAt
            event.post(tap: .cghidEventTap)
        }
    }

    func releaseHeld() {
        let point = state.withLock { current in
            let point = current.heldMouse
            current.heldMouse = nil
            return point
        }
        if let point { Self.release(at: point) }
    }

    private static func release(at point: CGPoint) {
        let up = CGEvent(
            mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point,
            mouseButton: .left)
        up?.setIntegerValueField(.eventSourceUserData, value: eventTag)
        up?.post(tap: .cghidEventTap)
    }
}
