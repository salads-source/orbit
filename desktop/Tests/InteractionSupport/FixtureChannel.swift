import Darwin
import Foundation
import OrbitCore

/// Only the child AppKit fixture's private stdin/stdout protocol. No AX,
/// screen capture, system input, account state or external application API.
package actor FixtureChannel {
    package init() {}
    package static let target = "native:org.orbit.fixture"

    package struct View: Codable, Sendable {
        package struct Control: Codable, Sendable {
            package let id, role, text: String
        }
        package let target, source, fingerprint: String
        package let width, height, generation: Int
        package let elements: [Control]
        package subscript(_ id: String) -> String? { elements.first { $0.id == id }?.text }
    }

    private let child = Process()
    private let input = Pipe()
    private let output = Pipe()

    package func start(root: URL, temporary: URL) throws {
        let app = root.appending(path: "build/OrbitFixture.app")
        guard let bundle = Bundle(url: app), bundle.bundleIdentifier == "org.orbit.fixture",
            let executable = bundle.executableURL, executable.lastPathComponent == "OrbitFixture",
            executable.resolvingSymlinksInPath().path == executable.path
        else { throw UserIssue("Run make fixture-desktop to build the AppKit fixture.") }
        let home = temporary.appending(path: "fixture", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        child.executableURL = executable
        child.environment = ["PATH": "/usr/bin:/bin", "HOME": home.path, "TMPDIR": home.path + "/"]
        child.arguments = ["--fixture-api", "-ApplePersistenceIgnoreState", "YES"]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
    }

    package func stop() async -> Bool {
        try? input.fileHandleForWriting.close()
        for _ in 0..<60 where child.isRunning {
            try? await Task.sleep(for: .milliseconds(50))
        }
        try? output.fileHandleForReading.close()
        if child.isRunning {
            child.terminate()
            return false
        }
        return child.terminationStatus == 0
    }

    package func view(after action: Action? = nil, fingerprint: String? = nil) throws -> View {
        var message = ["operation": action?.action.rawValue ?? "observe"]
        message["id"] = action?.target?.id
        message["value"] = action?.value
        message["fingerprint"] = fingerprint
        let request = try Wire.encode(message)
        guard child.isRunning, request.count < 2048 else { throw UserIssue("Fixture unavailable.") }
        try input.fileHandleForWriting.write(contentsOf: request + Data([10]))
        let reader = output.fileHandleForReading
        var bytes = Data()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while bytes.last != 10 {
            var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard ContinuousClock.now < deadline, Darwin.poll(&fd, 1, 4000) == 1, bytes.count < 4096
            else { throw UserIssue("The background fixture stopped responding.") }
            // FileHandle.read(upToCount:) can wait for a full buffer or
            // EOF. A live pipe stays open for subsequent observations.
            var chunk = [UInt8](repeating: 0, count: 4096 - bytes.count)
            let count = Darwin.read(fd.fd, &chunk, chunk.count)
            guard count > 0 else { throw UserIssue("The fixture denied this interaction.") }
            bytes.append(contentsOf: chunk.prefix(count))
        }
        let state = try Wire.decode(View.self, bytes)
        guard state.target == Self.target, state.source == "application",
            state.generation == 1, state.width > 0, state.height > 0,
            state.fingerprint.wholeMatch(of: /[0-9a-f]{64}/) != nil,
            state.elements.map(\.id) == ["fixture-search", "fixture-submit", "fixture-result"],
            state.elements.map(\.role) == ["textbox", "button", "text"],
            state["fixture-submit"] == "Run search",
            !state.elements.contains(where: { $0.text.contains("dummy-fixture-only") })
        else { throw UserIssue("Unexpected fixture observation.") }
        return state
    }
}

extension FixtureChannel {
    /// The fixture exposes exactly these two writes. Bind the pending approval
    /// to one native request, including the privately re-read AppKit state.
    package struct Permit {
        private let verb: Action.Verb
        private let nonce, observation, fingerprint, term: String

        package init?(
            review: Confirmation, observation: String, fingerprint: String, term: String,
            expected: Action.Verb
        ) {
            let description: String
            switch expected {
            case .type:
                description =
                    "Type “\(term)” → \(FixtureChannel.target) · textbox “Search” (fixture-search)"
            case .click:
                description = "Click → \(FixtureChannel.target) · button “Run search” (fixture-submit)"
            default: return nil
            }
            guard review.verb == expected, review.description == description,
                review.expiresAt > Date().timeIntervalSince1970, review.routineNavigation == nil,
                review.nonce.wholeMatch(of: /[0-9a-f]{48}/) != nil,
                observation.wholeMatch(of: /[0-9a-f]{32}/) != nil,
                fingerprint.wholeMatch(of: /[0-9a-f]{64}/) != nil
            else { return nil }
            self.verb = expected
            self.nonce = review.nonce
            self.observation = observation
            self.fingerprint = fingerprint
            self.term = term
        }

        package func accepts(_ request: NativeRequest) -> Bool {
            guard request.operation == .execute, request.target == FixtureChannel.target,
                request.mode == .background, request.generation == 1,
                request.fingerprint == fingerprint, request.approvalNonce == nonce,
                let action = request.action, action.action == verb,
                action.observationId == observation, action.target?.type == .element,
                action.target?.x == nil, action.target?.y == nil
            else { return false }
            return verb == .type
                ? action.target?.id == "fixture-search" && action.value == term
                : action.target?.id == "fixture-submit" && action.value == nil
        }
    }
}
