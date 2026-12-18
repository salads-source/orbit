import Darwin
import Foundation

/// Local Whisper receives a bounded WAV stream over a pipe, never an audio file or user command.
public enum Whisper {
    static var helper: URL? {
        let url = Bundle.main.bundleURL.appending(path: "Contents/Helpers/whisper-cli")
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
            FileManager.default.isExecutableFile(atPath: url.path)
        else { return nil }
        return url
    }

    public static var isAvailable: Bool { helper != nil }

    /// Let an opted-in listener distinguish an empty decode from a failed
    /// helper without exposing error internals or comparing translated text.
    package static func isNoSpeech(_ error: Error) -> Bool {
        if case WhisperError.noSpeech = error { return true }
        return false
    }

    /// Validate the local runtime and weights before requesting the microphone.
    public static func preflight(model: String) async throws {
        try Task.checkCancellation()
        let selected = try SpeechModel.lookup(model)
        guard isAvailable else { throw WhisperError.missingRuntime }
        _ = try await ModelFiles.local.verified(selected)
    }

    /// Called only from a confirmed local data reset. Leave unknown files untouched.
    public static func removeAllModels() async throws {
        try ModelFiles.local.removeAll()
    }

    /// The caller supplies 16 kHz, mono, signed 16-bit PCM.
    public static func transcribe(samples: [Int16], model: String) async throws -> String {
        try Task.checkCancellation()
        let selected = try SpeechModel.lookup(model)
        guard let helper else { throw WhisperError.missingRuntime }
        return try await recognize(samples: samples, model: selected, files: .local, executable: helper)
    }

    /// The developer check keeps its signed-off temporary weights separate
    /// from installed models. Use the bundled helper and the same SHA checks.
    package static func transcribeSample(_ samples: [Int16], in directory: URL) async throws -> String {
        guard let helper else { throw WhisperError.missingRuntime }
        return try await recognize(
            samples: samples, model: SpeechModel.lookup("base.en"),
            files: ModelFiles(directory: directory), executable: helper)
    }

    static func recognize(
        samples: [Int16], model: SpeechModel, files: ModelFiles, executable: URL
    ) async throws -> String {
        try Task.checkCancellation()
        let audio = try wav(samples)
        let weights = try await files.verified(model)
        let job = Recognition()
        return try await withTaskCancellationHandler {
            let output: String = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(
                        with: Result {
                            try job.run(
                                audio, weights: weights, language: model.language, executable: executable
                            )
                        })
                }
            }
            try Task.checkCancellation()
            return output
        } onCancel: {
            job.interrupt()
        }
    }

    package static func wav(_ samples: [Int16]) throws -> Data {
        guard samples.count <= 16_000 * 120 else { throw WhisperError.duration }
        guard samples.count >= 1_600, samples.contains(where: { abs(Int($0)) > 180 }) else {
            throw WhisperError.noSpeech
        }
        let count = UInt32(samples.count * 2)
        var data = Data(capacity: Int(count) + 44)
        func add<T: FixedWidthInteger>(_ value: T) {
            var bytes = value.littleEndian
            withUnsafeBytes(of: &bytes) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        add(count + 36)
        data.append(contentsOf: "WAVEfmt ".utf8)
        add(UInt32(16))
        add(UInt16(1))
        add(UInt16(1))
        add(UInt32(16_000))
        add(UInt32(32_000))
        add(UInt16(2))
        add(UInt16(16))
        data.append(contentsOf: "data".utf8)
        add(count)
        // The supported Apple Silicon target is little-endian.
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}

/// The lock covers launch, cancellation and timeout. All blocking pipe IO runs on a worker queue.
private final class Recognition: @unchecked Sendable {
    private let lock = NSLock()
    private var running: Process?
    private var cancelled = false
    private var timedOut = false

    func interrupt(timeout: Bool = false) {
        lock.withLock {
            if timeout { timedOut = true } else { cancelled = true }
            if let running, running.isRunning { running.terminate() }
        }
    }

    private func check() throws {
        if cancelled { throw CancellationError() }
        if timedOut { throw WhisperError.deadline }
    }

    func run(_ wav: Data, weights: URL, language: String, executable: URL) throws -> String {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        defer {
            try? writer.close()
            try? reader.close()
            lock.withLock {
                if let running, running.isRunning { running.terminate() }
                running = nil
            }
        }
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw WhisperError.transcription
        }
        process.executableURL = executable
        process.currentDirectoryURL = executable.deletingLastPathComponent()
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        // whisper.cpp routes stdin through its output-file path. Select text explicitly and
        // use "-" twice so both the waveform and the transcript stay off disk.
        process.arguments = [
            "--model", weights.path, "--language", language, "--no-prints", "--no-timestamps",
            "--output-txt", "--output-file", "-", "--file", "-",
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try lock.withLock {
            try check()
            do { try process.run() } catch { throw WhisperError.missingRuntime }
            running = process
        }
        let timeout = DispatchWorkItem { [weak self] in self?.interrupt(timeout: true) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: timeout)
        defer { timeout.cancel() }
        var result = Data()
        do {
            try writer.write(contentsOf: wav)
            try writer.close()
            while let bytes = try reader.read(upToCount: 4096), !bytes.isEmpty {
                guard result.count + bytes.count <= 32_768 else { throw WhisperError.transcription }
                result.append(bytes)
            }
            process.waitUntilExit()
        } catch {
            try lock.withLock { try check() }
            throw WhisperError.transcription
        }
        try lock.withLock { try check() }
        guard process.terminationStatus == 0, let raw = String(data: result, encoding: .utf8) else {
            throw WhisperError.transcription
        }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != "[BLANK_AUDIO]", text != "[silence]" else {
            throw WhisperError.noSpeech
        }
        return text
    }
}
