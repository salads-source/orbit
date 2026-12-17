#if ORBIT_DIRECTION_TRIAL
    import Darwin
    import Foundation
    import SpeechFixtureSupport
    import XCTest

    @testable import OrbitWhisper

    /// One opt-in fixture session. Only generated PCM crosses into Whisper.
    /// The caller may select four spoken words and cannot supply an audio path.
    final class DirectionSpeechTests: XCTestCase, @unchecked Sendable {
        private enum Failure: Error { case directory, request, timeout, runtime }
        private struct Recognition: Encodable {
            let start, duration, end: Double
            let transcript: String
        }

        private func direction(_ file: URL) throws -> String? {
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd == -1 && errno == ENOENT { return nil }
            guard fd >= 0 else { throw Failure.request }
            let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? stream.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_nlink == 1, info.st_uid == geteuid(), (2...7).contains(info.st_size),
                let data = try stream.read(upToCount: 8), data.count == info.st_size,
                let input = String(data: data, encoding: .utf8)
            else { throw Failure.request }
            let value = input.hasSuffix("\n") ? String(input.dropLast()) : input
            guard ["left", "right", "up", "down"].contains(value) else { throw Failure.request }
            return value
        }

        func testSyntheticDirections() async throws {
            let prefix = "/private/tmp/orbit-arrows-"
            let fm = FileManager.default
            var info = stat()
            guard let path = ProcessInfo.processInfo.environment["ORBIT_DIRECTION_DIR"],
                path.hasPrefix(prefix), UUID(uuidString: String(path.dropFirst(prefix.count))) != nil,
                lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                info.st_mode & 0o077 == 0, try fm.contentsOfDirectory(atPath: path).isEmpty
            else { throw Failure.directory }
            let root = URL(filePath: path)
            let repository = URL(filePath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let helper = repository.appending(path: "build/whisper/whisper-cli")
            guard fm.isExecutableFile(atPath: helper.path) else { throw Failure.runtime }
            let scratch = URL(filePath: "/private/tmp/orbit-synthetic-\(UUID().uuidString)")
            try fm.createDirectory(
                at: scratch, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: scratch) }
            let model = try SpeechModel.lookup("tiny.en")
            let files = ModelFiles(directory: scratch.appending(path: "Models"))
            try await files.install(model) { _ in }
            _ = try await files.verified(model)
            // Generate the four test sounds before the timekeeper starts.
            // No transcript, recognition result or future cue is precomputed.
            var clips: [String: (URL, [Int16])] = [:]
            for word in ["left", "right", "up", "down"] {
                let wav = scratch.appending(path: word + ".wav")
                clips[word] = (wav, try SyntheticVoice.samples("Move \(word).", at: wav))
            }
            try Data().write(to: root.appending(path: "ready"), options: .atomic)
            let done = root.appending(path: "done").path
            for number in 1...16 {
                let name = String(format: "%04d", number)
                let deadline = ContinuousClock.now.advanced(by: .seconds(180))
                while !fm.fileExists(atPath: done) {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else { throw Failure.timeout }
                    guard let word = try direction(root.appending(path: name + ".request")) else {
                        try await Task.sleep(for: .milliseconds(40))
                        continue
                    }
                    guard let (wav, samples) = clips[word] else { throw Failure.request }
                    try fm.copyItem(at: wav, to: root.appending(path: name + ".wav"))
                    let duration = Double(samples.count) / 16_000
                    let start = Date().timeIntervalSince1970
                    try await Task.sleep(for: .seconds(duration))
                    guard !fm.fileExists(atPath: done) else { return }
                    let transcript = try await Whisper.recognize(
                        samples: samples, model: model, files: files, executable: helper)
                    let report = Recognition(
                        start: start, duration: duration,
                        end: Date().timeIntervalSince1970, transcript: transcript)
                    guard !fm.fileExists(atPath: done) else { return }
                    try JSONEncoder().encode(report).write(
                        to: root.appending(path: name + ".json"), options: .atomic)
                    break
                }
                if fm.fileExists(atPath: done) { return }
            }
        }
    }
#endif
