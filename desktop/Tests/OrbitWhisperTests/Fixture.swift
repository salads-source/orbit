import CryptoKit
import Foundation

@testable import OrbitWhisper

struct TemporaryWorkspace {
    let root: URL
    let files: ModelFiles
    let model: SpeechModel
    let data = Data("A synthetic tiny speech model.".utf8)

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        files = ModelFiles(directory: root.appending(path: "Models"))
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        model = SpeechModel(
            id: "fixture.en", title: "Test fixture", bytes: Int64(data.count), digest: digest)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    func clean() { try? FileManager.default.removeItem(at: root) }

    func syntheticDownload(_ bytes: Data? = nil) -> SyntheticWeights {
        SyntheticWeights(url: root.appending(path: UUID().uuidString), data: bytes ?? data)
    }
}

struct SyntheticWeights: ModelTransport {
    let url: URL
    let data: Data

    func fetch(_ model: SpeechModel, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        try Task.checkCancellation()
        try data.write(to: url)
        progress(Int64(data.count / 2))
        return url
    }
}

final class Samples: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int64] = []
    func add(_ bytes: Int64) { lock.withLock { counts.append(bytes) } }
    var values: [Int64] { lock.withLock { counts } }
}
