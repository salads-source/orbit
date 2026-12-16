import Foundation
import OrbitCore
import Security

public struct EngineConfiguration: Sendable {
    public let python: URL
    public let data: URL
    public let socketPath: String
    public let bundled: Bool

    public init(python: URL, data: URL, socketPath: String, bundled: Bool = false) {
        self.python = python
        self.data = data
        self.socketPath = socketPath
        self.bundled = bundled
    }

    public static func local(testDirectory: URL? = nil) -> Self {
        let configured = Bundle.main.object(forInfoDictionaryKey: "OrbitProjectRoot") as? String
        let bundled = Bundle.main.object(forInfoDictionaryKey: "OrbitBundledRuntime") as? Bool == true
        let resources =
            Bundle.main.resourceURL ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Resources")
        let embedded = resources.appendingPathComponent("OrbitRuntime")
        #if DEBUG
            let fallback = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
        #else
            let fallback = embedded
        #endif
        let root = bundled ? embedded : configured.map { URL(fileURLWithPath: $0) } ?? fallback
        let python = root.appendingPathComponent("engine/.venv/bin/python")
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let data =
            testDirectory?.appendingPathComponent("data") ?? support.appendingPathComponent(Brand.name)
        let path = testDirectory?.appendingPathComponent("run").path ?? "/tmp/orbit-\(geteuid())"
        return Self(python: python, data: data, socketPath: path + "/control.sock", bundled: bundled)
    }

    static func randomToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw IPCError.identity
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public var engineDirectory: URL {
        python.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    public var projectRoot: URL { engineDirectory.deletingLastPathComponent() }

    private func ensurePrivateDirectory(_ url: URL) throws {
        if mkdir(url.path, 0o700) < 0 && errno != EEXIST { throw IPCError.identity }
        var attributes = stat()
        guard lstat(url.path, &attributes) == 0,
            attributes.st_mode & S_IFMT == S_IFDIR,
            attributes.st_uid == geteuid(), attributes.st_mode & 0o077 == 0
        else { throw IPCError.identity }
    }

    func launch(token: String) throws -> (Process, FileHandle) {
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw IPCError.missingEngine
        }
        let script = engineDirectory.appendingPathComponent("launch.py")
        guard FileManager.default.fileExists(atPath: script.path) else { throw IPCError.missingEngine }
        try ensurePrivateDirectory(data)
        try ensurePrivateDirectory(URL(fileURLWithPath: socketPath).deletingLastPathComponent())
        let process = Process()
        let input = Pipe()
        process.executableURL = python
        process.currentDirectoryURL = engineDirectory
        process.arguments = [
            "-I", "-B", "-u", script.path, "--socket", socketPath, "--data", data.path,
        ]
        let allowed = ["HOME", "PATH", "LANG", "LC_ALL", "TMPDIR", "PLAYWRIGHT_BROWSERS_PATH"]
        process.environment = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        process.standardInput = input
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        do {
            try input.fileHandleForWriting.write(contentsOf: Data((token + "\n").utf8))
        } catch {
            if process.isRunning { process.terminate() }
            throw IPCError.offline
        }
        return (process, input.fileHandleForWriting)
    }
}
