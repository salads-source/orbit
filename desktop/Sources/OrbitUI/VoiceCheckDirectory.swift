import Darwin
import Foundation

/// Only the generated-speech diagnostic uses this one-shot folder. No
/// command-line path, folder enumeration or application data is accepted.
struct VoiceCheckLocation: Sendable {
    let bundle: URL
    let folder: URL

    init?(bundle: URL, id: String) {
        guard let token = UUID(uuidString: id), token.uuidString == id,
            bundle.isFileURL, (bundle.host ?? "").isEmpty,
            bundle.query == nil, bundle.fragment == nil, bundle.pathExtension == "app",
            bundle.deletingLastPathComponent().lastPathComponent == "build",
            !bundle.pathComponents.contains(where: { $0 == "." || $0 == ".." })
        else { return nil }
        self.bundle = Self.canonical(bundle)
        folder = Self.canonical(FileManager.default.temporaryDirectory)
            .appending(path: "voice-check-" + id, directoryHint: .isDirectory)
    }

    /// Darwin returns /var/folders/... on some launches. Expand only this
    /// system alias. O_NOFOLLOW_ANY rejects any additional link in the path.
    private static func canonical(_ directory: URL) -> URL {
        let path = directory.path
        return path.hasPrefix("/var/")
            ? URL(filePath: "/private" + path, directoryHint: .isDirectory) : directory
    }

    func claim() async throws -> VoiceCheckDirectory {
        try await voiceCheckIO { try VoiceCheckDirectory(self) }
    }
}

/// A blocked open cannot hold the window or prevent stopping the trial.
/// Cancellation detaches the consumer immediately and disallows late input.
func voiceCheckIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try Task.checkCancellation()
    let (stream, continuation) = AsyncThrowingStream<T, Error>.makeStream(
        bufferingPolicy: .bufferingNewest(1))
    let worker = Task.detached(priority: .userInitiated) {
        do {
            try Task.checkCancellation()
            let value = try work()
            try Task.checkCancellation()
            continuation.yield(value)
            continuation.finish()
        } catch { continuation.finish(throwing: error) }
    }
    defer { worker.cancel() }
    for try await value in stream {
        try Task.checkCancellation()
        return value
    }
    throw CancellationError()
}

final class VoiceCheckDirectory: Sendable {
    private let directory: FileHandle
    private let phase: FileHandle
    private let original: stat
    private let sample: stat
    private let model: stat
    private let folder: URL
    var weights: URL { folder.appending(path: "weights", directoryHint: .isDirectory) }
    var output: URL { folder.appending(path: "result.mp4", directoryHint: .notDirectory) }
    private static let invalid = CocoaError(.fileReadCorruptFile)

    private static func openFolder(_ url: URL, privateAccess: Bool) throws -> FileHandle {
        try Task.checkCancellation()
        let flags = privateAccess ? O_RDONLY : O_EVTONLY
        let fd = open(url.path, flags | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
            info.st_mode & S_IFMT == S_IFDIR, !privateAccess || info.st_mode & 0o077 == 0
        else { throw invalid }
        return handle
    }

    private static func file(_ fd: Int32, _ name: String, allowEmpty: Bool = false) throws -> stat {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_uid == geteuid(),
            info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
            info.st_mode & 0o6177 == 0, allowEmpty || info.st_size > 0,
            info.st_flags & UInt32(SF_DATALESS) == 0
        else { throw invalid }
        return info
    }

    private static func weightFile(_ directory: Int32) throws -> stat {
        let fd = openat(directory, "weights", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw invalid
        }
        // Whisper separately checks the pinned byte count and SHA-256.
        return try file(fd, "ggml-base.en.bin")
    }

    private static func vacant(_ fd: Int32) -> Bool {
        var info = stat()
        return fstatat(fd, "result.mp4", &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
    }

    fileprivate init(_ location: VoiceCheckLocation) throws {
        _ = try Self.openFolder(location.bundle.deletingLastPathComponent(), privateAccess: false)
        _ = try Self.openFolder(location.bundle, privateAccess: false)
        folder = location.folder
        _ = try Self.openFolder(folder.deletingLastPathComponent(), privateAccess: true)
        directory = try Self.openFolder(folder, privateAccess: true)
        let fd = directory.fileDescriptor
        var info = stat()
        guard fstat(fd, &info) == 0, Self.vacant(fd) else { throw Self.invalid }
        original = info
        sample = try Self.file(fd, "sample.txt")
        guard sample.st_size <= 160 else { throw Self.invalid }
        model = try Self.weightFile(fd)
        try Task.checkCancellation()
        // This is both progress and the one-shot claim, including failed checks.
        let marker = openat(fd, "phase", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard marker >= 0 else { throw Self.invalid }
        phase = FileHandle(fileDescriptor: marker, closeOnDealloc: true)
    }

    private static func same(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
            && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    private func check() throws {
        let current = try Self.openFolder(folder, privateAccess: true)
        var info = stat()
        var marker = stat()
        let fd = current.fileDescriptor
        defer { try? current.close() }
        guard fstat(fd, &info) == 0, info.st_ino == original.st_ino, info.st_dev == original.st_dev,
            fstat(phase.fileDescriptor, &marker) == 0,
            try Self.same(marker, Self.file(fd, "phase", allowEmpty: true)),
            Self.vacant(fd), try Self.same(sample, Self.file(fd, "sample.txt")),
            try Self.same(model, Self.weightFile(fd))
        else { throw Self.invalid }
        try Task.checkCancellation()
    }

    func validate() async throws { try await voiceCheckIO { try self.check() } }

    func readSample() async throws -> String {
        try await voiceCheckIO { [self] in
            try check()
            let fd = openat(
                directory.fileDescriptor, "sample.txt", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw Self.invalid }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            try Task.checkCancellation()
            var info = stat()
            guard fstat(fd, &info) == 0, Self.same(sample, info),
                let data = try file.read(upToCount: 161), data.count == sample.st_size,
                let text = String(data: data, encoding: .utf8)
            else { throw Self.invalid }
            try check()
            return text
        }
    }

    /// Only trusted status constants are written to the claimed descriptor.
    func mark(_ name: String) {
        let data = Data((name + "\n").utf8)
        let fd = phase.fileDescriptor
        data.withUnsafeBytes { bytes in
            if pwrite(fd, bytes.baseAddress, bytes.count, 0) == bytes.count {
                _ = ftruncate(fd, off_t(bytes.count))
            }
        }
    }
}
