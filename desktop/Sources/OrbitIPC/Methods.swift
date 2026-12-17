import Foundation
import OrbitCore

public enum TaskControl: String, Sendable {
    case pause, resume, cancel, revoke, intervene
    case finishWorkspace = "finish_workspace"
}

public enum GlobalControl: String, Sendable {
    case stop
    case pauseAll = "pause_all"
    case resetStop = "reset_stop"
    case clearHistory = "clear_history"
}

private struct Identifier: Codable, Sendable { let id: String }
private struct Priority: Encodable, Sendable { let id: String; let priority: Int }
struct Approval: Encodable, Sendable {
    let id: String
    let nonce: String
    let allow: Bool
    let routineNavigation: Bool?

    init(id: String, nonce: String, allow: Bool, routineNavigation: Bool = false) {
        self.id = id
        self.nonce = nonce
        self.allow = allow
        self.routineNavigation = allow && routineNavigation ? true : nil
    }
}
private struct Followup: Encodable, Sendable {
    let id: String
    let goal: String
    let directScroll: ScrollReview?
    let plannerScroll: Bool
    let readyAt: Double?
}
private struct Configuration: Encodable, Sendable { let maxConcurrency, retentionDays: Int }
private struct CurrentTab: Encodable, Sendable {
    let allowedOrigins: [String]
    let openUrl: String?
    let selectionId: String
    let unchangedSinceMs: Int64?
}
private struct Selection: Encodable, Sendable { let selectionId: String }
private struct NewAttachment: Decodable, Sendable { let created: Bool }
private struct SelectedTab: Decodable, Sendable {
    let binding: TabBinding
    let created: Bool
    init(from decoder: Decoder) throws {
        binding = try TabBinding(from: decoder)
        created = try NewAttachment(from: decoder).created
    }
}

private struct NativeReply<T: Encodable & Sendable>: Encodable, Sendable {
    let requestId: String
    let result: T?
    let error: String?
}

extension EngineClient {
    public func health() async throws {
        _ = try await call("health", Empty(), as: Empty.self, timeout: .seconds(4))
    }
    public func snapshot() async throws -> Snapshot {
        try await call("snapshot", Empty(), as: Snapshot.self)
    }
    public func currentTab(
        allowedOrigins: [String], openURL: String? = nil, selectionID: String,
        unchangedSinceMs: Int64? = nil
    ) async throws -> (binding: TabBinding, created: Bool) {
        if let start = unchangedSinceMs, openURL != nil || start <= 0 {
            throw IPCError.badFrame
        }
        let input = CurrentTab(
            allowedOrigins: allowedOrigins, openUrl: openURL, selectionId: selectionID,
            unchangedSinceMs: unchangedSinceMs)
        let result = try await call(
            "current_tab", input, as: SelectedTab.self, timeout: .seconds(openURL == nil ? 8 : 13))
        return (result.binding, result.created)
    }
    public func cancelTabSelection(_ id: String) async throws {
        _ = try await call("cancel_current", Selection(selectionId: id), as: Empty.self)
    }
    public func create(_ start: Start) async throws -> String {
        try await call("start", start, as: Identifier.self).id
    }
    public func control(_ command: GlobalControl) async throws {
        switch command {
        case .stop: try await stopNow()
        case .resetStop: try await rearm()
        default: _ = try await call(command.rawValue, Empty(), as: Empty.self)
        }
    }
    public func control(_ command: TaskControl, id: String) async throws {
        _ = try await call(command.rawValue, Identifier(id: id), as: Empty.self)
    }
    public func approve(id: String, nonce: String, allow: Bool, routineNavigation: Bool = false)
        async throws
    {
        let reply = Approval(id: id, nonce: nonce, allow: allow, routineNavigation: routineNavigation)
        _ = try await call("approve", reply, as: Empty.self)
    }
    public func followup(
        id: String, goal: String, directScroll: ScrollReview? = nil, plannerScroll: Bool = false,
        readyAt: Double? = nil
    ) async throws {
        _ = try await call(
            "followup",
            Followup(
                id: id, goal: goal, directScroll: directScroll, plannerScroll: plannerScroll,
                readyAt: readyAt),
            as: Empty.self)
    }
    public func followup(_ arrow: DirectArrow) async throws {
        _ = try await call("followup", arrow, as: Empty.self)
    }
    public func setPriority(id: String, priority: Int) async throws {
        _ = try await call("priority", Priority(id: id, priority: priority), as: Empty.self)
    }
    public func configure(limit: Int, retention: Int) async throws {
        _ = try await call(
            "configure", Configuration(maxConcurrency: limit, retentionDays: retention),
            as: Empty.self)
    }
    public func nativeResult<T: Encodable & Sendable>(_ request: NativeRequest, _ result: T) async throws
    {
        _ = try await call(
            "native.result",
            NativeReply(
                requestId: request.requestId, result: result,
                error: nil), as: Empty.self)
    }
    public func nativeFailure(_ request: NativeRequest, _ reason: String) async throws {
        _ = try await call(
            "native.result",
            NativeReply<Empty>(
                requestId: request.requestId, result: nil,
                error: reason), as: Empty.self)
    }
}
