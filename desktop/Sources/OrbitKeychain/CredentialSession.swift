import Foundation
import Observation
import OrbitCore

/// The Security framework can block on a password prompt. Its worker must
/// never own the lock switch, the expiry timer or the UI's revocation token.
public protocol CredentialStore: Sendable {
    func get(_ account: String) async throws -> String?
    func save(_ key: String, account: String) async throws
    func remove(account: String?) async throws
}

extension Vault: CredentialStore {}

@MainActor struct CredentialClock {
    typealias Instant = ContinuousClock.Instant
    let now: () -> Instant
    let sleep: (Instant) async throws -> Void
    static let continuous = CredentialClock(
        now: { .now }, sleep: { try await ContinuousClock().sleep(until: $0) })
}

/// A launch-local choice, never part of Preferences. Each entry is keyed by
/// Profile.account, which includes the provider kind and the exact destination.
@MainActor @Observable public final class CredentialSession {
    private struct Lookup {
        let id = UUID()
        let work: Task<String?, any Error>
    }

    @ObservationIgnored private let store: any CredentialStore
    @ObservationIgnored private let clock: CredentialClock
    @ObservationIgnored private var values: [String: String] = [:]
    @ObservationIgnored private var pending: [String: Lookup] = [:]
    @ObservationIgnored private var deadline: CredentialClock.Instant?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    public private(set) var revision = UUID()
    public private(set) var retainedCount = 0
    public private(set) var changing = false
    public var reuseEnabled = false {
        didSet { if oldValue != reuseEnabled { forget() } }
    }

    public convenience init(store: any CredentialStore = Vault()) {
        self.init(store: store, clock: .continuous)
    }

    init(store: any CredentialStore, clock: CredentialClock) {
        self.store = store
        self.clock = clock
    }

    public func forget() {
        revision = UUID()
        for lookup in pending.values { lookup.work.cancel() }
        pending.removeAll()
        expiry?.cancel()
        expiry = nil
        deadline = nil
        values.removeAll(keepingCapacity: false)
        retainedCount = 0
    }

    public func lock() {
        if reuseEnabled { reuseEnabled = false } else { forget() }
    }

    private func expireIfNeeded() {
        if let deadline, clock.now() >= deadline { forget() }
    }

    private func beginWindow() {
        let end = clock.now().advanced(by: .seconds(600))
        deadline = end
        let window = revision
        expiry = Task { [weak self, clock] in
            do { try await clock.sleep(end) } catch { return }
            guard let self, self.revision == window else { return }
            self.forget()
        }
    }

    private func read(_ account: String) async throws -> String? {
        guard reuseEnabled else { return try await store.get(account) }
        let lookup: Lookup
        if let existing = pending[account] {
            lookup = existing
        } else {
            guard pending.count < 2 else { throw UserIssue("Wait for Keychain to finish.") }
            lookup = Lookup(
                work: Task { [store] in
                    try Task.checkCancellation()
                    let result = try await store.get(account)
                    try Task.checkCancellation()
                    return result
                })
            pending[account] = lookup
        }
        defer { if pending[account]?.id == lookup.id { pending[account] = nil } }
        // An individual caller's cancellation must not cancel a second caller.
        return try await lookup.work.value
    }

    public func get(_ account: String, allowReuse: Bool = true) async throws -> String? {
        try Task.checkCancellation()
        expireIfNeeded()
        guard !changing else { throw UserIssue("Wait for the Keychain change to finish.") }
        if allowReuse, let cached = values[account] { return cached }
        let before = revision
        let result = try await allowReuse ? read(account) : store.get(account)
        try Task.checkCancellation()
        expireIfNeeded()
        guard before == revision else { throw CancellationError() }
        // At most one planner and one decision profile. Neither role can
        // extend a window started by an earlier lookup.
        if allowReuse, reuseEnabled, let result, values.count < 2 {
            if deadline == nil { beginWindow() }
            values[account] = result
            retainedCount = values.count
        }
        return result
    }

    public func save(_ key: String, account: String) async throws {
        try beginChange()
        defer { changing = false }
        try await store.save(key, account: account)
    }

    public func remove(account: String? = nil) async throws {
        try beginChange()
        defer { changing = false }
        try await store.remove(account: account)
    }

    private func beginChange() throws {
        guard !changing else { throw UserIssue("Wait for the Keychain change to finish.") }
        forget()
        changing = true
    }
}
