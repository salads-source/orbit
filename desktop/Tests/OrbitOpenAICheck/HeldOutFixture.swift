#if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
    import CryptoKit
    import Darwin
    import Foundation
    import OrbitIPC

    /// The test does not accept external URLs or a caller-authored catalog.
    /// Launch the pinned server in a clean directory and read its private
    /// ready file. Its only contact with Orbit is the synthetic browser page.
    @MainActor final class HeldOutFixture {
        typealias Failure = OrbitOpenAICheck.Failure
        static let pin = "b149411598142191f09c8b90194cb0b73a2c44555cfee08db9c3e9b0609f442b"
        let seed = UUID().uuidString
        let root = URL(filePath: "/private/tmp/orbit-held-\(UUID().uuidString)")
        let engineRoot = URL(filePath: "/private/tmp/orbit-check-\(UUID().uuidString)")
        let process = Process()
        private let files = FileManager.default
        private var created: [URL] = []
        private var launched = false

        private func create(_ url: URL) throws {
            guard mkdir(url.path, 0o700) == 0 else { throw Failure.target }
            created.append(url)
        }

        private func read(_ path: URL, privateFile: Bool = true) throws -> Data {
            let fd = open(path.path, O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_RDONLY)
            guard fd >= 0 else { throw Failure.evidence }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                (1...131_072).contains(info.st_size),
                !privateFile
                    || (info.st_uid == geteuid() && info.st_mode & 0o077 == 0
                        && info.st_nlink == 1),
                let bytes = try file.read(upToCount: 131_073), bytes.count == info.st_size
            else { throw Failure.evidence }
            return bytes
        }

        private func prepare(_ config: EngineConfiguration) throws -> URL {
            func digest(_ data: Data) -> String {
                SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            let source = config.projectRoot.appending(path: "benchmarks/held_out")
            let manifest = try read(source.appending(path: "SHA256SUMS"), privateFile: false)
            guard digest(manifest) == Self.pin else { throw Failure.evidence }
            let runtime = engineRoot.appending(path: "fixture")
            try create(runtime)
            var needed: Set<String> = ["server.py", "tasks.py", "desk.css", "desk.js"]
            for row in String(decoding: manifest, as: UTF8.self).split(separator: "\n") {
                let parts = row.split(separator: " ")
                guard parts.count == 2, !parts[1].contains("/") else { throw Failure.evidence }
                let name = String(parts[1])
                let asset = try read(source.appending(path: name), privateFile: false)
                guard digest(asset) == parts[0] else { throw Failure.evidence }
                if needed.remove(name) != nil {
                    try asset.write(to: runtime.appending(path: name), options: .withoutOverwriting)
                }
            }
            guard needed.isEmpty else { throw Failure.evidence }
            return runtime.appending(path: "server.py")
        }

        func launch() async throws -> (EngineConfiguration, HeldOutCatalog) {
            guard !launched, created.isEmpty else { throw Failure.target }
            try create(root)
            try create(engineRoot)
            let config = EngineConfiguration.local(testDirectory: engineRoot)
            guard !config.bundled else { throw Failure.settings }
            let script = try prepare(config)
            process.executableURL = config.python
            process.arguments = ["-I", "-B", script.path, root.path, seed]
            process.environment = ["LANG": "C"]
            process.currentDirectoryURL = script.deletingLastPathComponent()
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            launched = true
            let ready = root.appending(path: "ready")
            for _ in 0..<250 {
                guard process.isRunning else { throw Failure.browser }
                if files.fileExists(atPath: ready.path) {
                    return (config, try HeldOutCatalog.parse(read(ready)))
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw Failure.timeout
        }

        func stop() async throws {
            guard launched, process.isRunning else { throw Failure.browser }
            try Data().write(to: root.appending(path: "finish"), options: .withoutOverwriting)
            for _ in 0..<250 where process.isRunning {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard !process.isRunning, process.terminationReason == .exit,
                process.terminationStatus == 0
            else { throw Failure.evidence }
        }

        func score(_ id: String) throws -> HeldOutScore {
            guard launched, !process.isRunning, process.terminationStatus == 0,
                id.wholeMatch(of: /[a-f0-9]{20}/) != nil
            else { throw Failure.evidence }
            return try JSONDecoder().decode(
                HeldOutScore.self, from: read(root.appending(path: id + ".json")))
        }

        func cleanup() async {
            if launched, process.isRunning {
                process.terminate()
                for _ in 0..<250 where process.isRunning {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                if process.isRunning { return }
            }
            for url in created.reversed() { try? files.removeItem(at: url) }
            created.removeAll()
        }
    }
#endif
