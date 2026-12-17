import CoreGraphics
import Foundation
import OrbitCore
import os

/// The UI can invalidate an epoch and release a held mouse button without waiting for the AX actor.
public final class NativeGate: Sendable {
    private struct State {
        var epoch = 0
        var paused = false
        var review: Confirmation?
        var inputExpires: Double?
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

    public func permitOneAction(_ review: Confirmation) {
        state.withLock { current in
            if !current.paused && !current.revoked { current.review = review }
        }
    }

    public func cancel(revoke: Bool = false) {
        let held = state.withLock { current in
            current.epoch += 1
            current.paused = true
            current.revoked = current.revoked || revoke
            current.review = nil
            current.inputExpires = nil
            let point = current.heldMouse
            current.heldMouse = nil
            return point
        }
        if let held { Self.release(at: held) }
    }

    public func resume() {
        state.withLock { if !$0.revoked { $0.paused = false } }
    }

    package func begin(_ verb: Action.Verb? = nil, nonce: String? = nil) throws -> Int {
        guard active, !Task.isCancelled else { throw CancellationError() }
        return try state.withLock { current in
            guard !current.paused && !current.revoked else { throw CancellationError() }
            current.epoch += 1
            current.inputExpires = nil
            if let verb, verb.mutates {
                let review = current.review
                current.review = nil
                guard (mode == .companion || mode == .background), !readOnly,
                    let review, review.verb == verb, review.nonce.utf8.count == 48,
                    review.nonce == nonce, Date().timeIntervalSince1970 < review.expiresAt
                else {
                    throw UserIssue("A single confirmed action is required.")
                }
                current.inputExpires = review.expiresAt
            }
            return current.epoch
        }
    }

    package func check(_ epoch: Int) throws {
        guard active, !Task.isCancelled,
            state.withLock({ current in
                current.epoch == epoch
                    && (current.inputExpires ?? .infinity) > Date().timeIntervalSince1970
            })
        else {
            throw CancellationError()
        }
    }

    func post(_ event: CGEvent, epoch: Int, heldAt: CGPoint? = nil) throws {
        guard mode == .companion, connected(), ContinuousClock.now < deadline else {
            throw CancellationError()
        }
        try state.withLockUnchecked { current in
            guard !current.paused, !current.revoked, current.epoch == epoch, !Task.isCancelled,
                let expires = current.inputExpires, expires > Date().timeIntervalSince1970
            else {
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
