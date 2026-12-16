import CryptoKit
import Darwin
import Foundation
import OrbitCore
import os

enum Installation: Sendable, Equatable { case missing, installed, damaged }

struct ModelFiles: Sendable {
    let directory: URL
    private let revision = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    static let local: ModelFiles = {
        let root = URL.applicationSupportDirectory
            .appending(path: Brand.name, directoryHint: .isDirectory)
            .appending(path: "SpeechModels", directoryHint: .isDirectory)
        return ModelFiles(directory: root)
    }()

    func location(_ model: SpeechModel) -> URL { directory.appending(path: model.file) }

    func status(_ model: SpeechModel) async -> Installation {
        let file = location(model)
        guard FileManager.default.fileExists(atPath: file.path) else { return .missing }
        do {
            _ = try await verified(model)
            return .installed
        } catch {
            return .damaged
        }
    }

    func verified(_ model: SpeechModel) async throws -> URL {
        try Task.checkCancellation()
        let file = location(model)
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw WhisperError.missingModel
        }
        try checkDirectory()
        try await Self.verify(file, against: model)
        return file
    }

    private func privateDirectory(_ url: URL) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw WhisperError.storage
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else { throw WhisperError.storage }
        return true
    }

    private func checkDirectory() throws {
        guard try privateDirectory(directory.deletingLastPathComponent()),
            try privateDirectory(directory)
        else { throw WhisperError.storage }
    }

    private static func verify(_ file: URL, against model: SpeechModel) async throws {
        // Hash in bounded chunks off the interface thread. Never follow a substitute symlink.
        let work = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw WhisperError.invalidModel }
            let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? stream.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                info.st_uid == getuid(), info.st_size == model.bytes
            else { throw WhisperError.invalidModel }
            var sha = SHA256()
            var received: Int64 = 0
            while let chunk = try stream.read(upToCount: 1_048_576), !chunk.isEmpty {
                try Task.checkCancellation()
                received += Int64(chunk.count)
                guard received <= model.bytes else { throw WhisperError.invalidModel }
                sha.update(data: chunk)
            }
            let hex = sha.finalize().map { String(format: "%02x", $0) }.joined()
            guard received == model.bytes, hex == model.digest else { throw WhisperError.invalidModel }
        }
        try await withTaskCancellationHandler {
            try await work.value
            try Task.checkCancellation()
        } onCancel: {
            work.cancel()
        }
    }

    func install(
        _ model: SpeechModel, using transport: any ModelTransport = WeightDownload(),
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        try Task.checkCancellation()
        let startingRevision = self.revision.withLock { $0 }
        guard try privateDirectory(directory.deletingLastPathComponent()) else {
            throw WhisperError.storage
        }
        let file = try await transport.fetch(model, progress: progress)
        defer { _ = unlink(file.path) }
        try await Self.verify(file, against: model)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try self.revision.withLock { revision in
            try Task.checkCancellation()
            guard startingRevision == revision else { throw CancellationError() }
            guard try privateDirectory(directory.deletingLastPathComponent()) else {
                throw WhisperError.storage
            }
            guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else {
                throw WhisperError.storage
            }
            try checkDirectory()
            // Never overwrite existing files. A data reset also invalidates pending downloads.
            let destination = location(model)
            guard !FileManager.default.fileExists(atPath: destination.path) else {
                throw WhisperError.storage
            }
            try FileManager.default.moveItem(at: file, to: destination)
        }
        progress(model.bytes)
    }

    func remove(_ model: SpeechModel) throws {
        try self.revision.withLock { revision in
            revision &+= 1
            try checkDirectory()
            try removeOwnedFile(model)
        }
    }

    func removeAll() throws {
        try self.revision.withLock { revision in
            revision &+= 1
            guard try privateDirectory(directory.deletingLastPathComponent()),
                try privateDirectory(directory)
            else { return }
            for model in SpeechModel.all {
                try removeOwnedFile(model)
            }
        }
    }

    private func removeOwnedFile(_ model: SpeechModel) throws {
        let path = location(model).path
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return }
            throw WhisperError.storage
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(), unlink(path) == 0
        else { throw WhisperError.storage }
    }
}
