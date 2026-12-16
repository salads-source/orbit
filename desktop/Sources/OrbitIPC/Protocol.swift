import Foundation
import OrbitCore

public enum IPCError: Error, LocalizedError, Sendable, Equatable {
    case offline
    case missingEngine
    case timedOut
    case incompatible
    case badFrame
    case identity
    case busy
    case rejected(Int, String)

    public var errorDescription: String? {
        switch self {
        case .offline: "The local engine disconnected. No more actions will run."
        case .missingEngine:
            "The local engine could not be found. Run make bootstrap and rebuild the app."
        case .timedOut: "The engine took too long to respond. Check the task before trying again."
        case .incompatible: "The engine uses a different protocol. Rebuild both components."
        case .badFrame: "Orbit received an invalid local response."
        case .identity: "The local engine identity could not be verified."
        case .busy: "The local engine is busy. Please try again."
        case .rejected(_, let message): message
        }
    }
}

public enum Incoming: Sendable {
    case snapshot(Snapshot)
    case native(NativeRequest)
    case cancelNative(String, willResume: Bool)
    case disconnected
}

public struct Empty: Codable, Sendable {
    public init() {}
}

struct Hello: Encodable, Sendable {
    let version: Int
    let token: String
}
struct Version: Decodable, Sendable { let version: Int }
struct Event: Decodable, Sendable { let snapshot: Snapshot }
struct CancelRequest: Decodable, Sendable { let taskId: String; let willResume: Bool? }

struct Outgoing<Params: Encodable>: Encodable {
    let jsonrpc = "2.0"
    let id: Int
    let method: String
    let params: Params
}

struct Envelope: Decodable {
    let jsonrpc: String
    let id: Int?
    let method: String?
    let error: Failure?
    struct Failure: Decodable {
        let code: Int
        let message: String
    }
}
struct Push<Params: Decodable>: Decodable { let params: Params }
struct Response<Result: Decodable>: Decodable { let result: Result }
