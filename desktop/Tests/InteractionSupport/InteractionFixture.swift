import CryptoKit
import Foundation
import OrbitCore
import OrbitIPC

/// The check executable is outside the application. No URL, caller's prompt,
/// model or action can be passed in. Only the pre-reviewed suites can run.
package struct InteractionPermit: Decodable, Equatable {
    package let verb, role, text: String
    package var value: String?

    package func allows(_ approval: Confirmation, in rows: [JSONValue], origin: String) -> Bool {
        guard approval.verb.rawValue == verb else { return false }
        let controls = rows.filter { $0["role"]?.string == role && $0["text"]?.string == text }
        guard controls.count == 1, let id = controls[0]["id"]?.string, !id.isEmpty else { return false }
        let args = value.map { " “\($0)”" } ?? ""
        return approval.description
            == "\(verb.capitalized)\(args) → web · \(origin) · \(role) “\(text)” (\(id))"
    }
}

package struct InteractionEntry: Decodable {
    package let id, url, goal: String
    package let readOnly: Bool
    package var followup: String?
    package let permits: [InteractionPermit]
    package let expectedWrites, maxActions: Int

    package func routed() throws -> Bool {
        try CommandIntent.parse("Open \(url) and \(goal)") == .website(url: url, instruction: goal)
    }
}

package struct InteractionOutcome: Decodable {
    package let passed: Bool
    package let writes, clicks, rejected: Int
    package let answer: String?
    package func correct(_ summary: String?) -> Bool {
        guard let answer else { return summary == nil }
        let prefix = "Model response · "
        guard let summary, summary.hasPrefix(prefix) else { return false }
        let reply = String(summary.dropFirst(prefix.count)).trimmingCharacters(
            in: .whitespacesAndNewlines)
        return ["", ".", "!"].contains { reply.lowercased() == answer.lowercased() + $0 }
    }
}

@MainActor package final class InteractionFixture {
    package enum Failure: Error { case evidence, browser, target }
    package struct Catalog: Decodable {
        package let origin: String
        package let tasks: [InteractionEntry]
    }
    package enum Kind: String {
        case session, play
        var paths: Set<String> {
            switch self {
            case .session: ["/shelves", "/proofs", "/rehearsals", "/workshops"]
            case .play: ["/play"]
            }
        }
        var frozen: String {
            switch self {
            case .session: "9b406ed72f86b61b7220e60cfd7334e4f3560ad972b8088eaf7ef78d1c80e40d"
            case .play: "26032acd0c6cee3c0ef3931e8040dae4178d0e3a44ef6af5c343aa2f96423f2f"
            }
        }
    }
    package let kind: Kind
    package let root: URL
    package let child = Process()
    package let seed: String
    private var created = false
    package init(_ kind: Kind, seed: UUID = UUID()) {
        self.seed = seed.uuidString
        self.kind = kind
        root = URL(filePath: "/private/tmp/orbit-\(kind.rawValue)-\(UUID().uuidString)")
    }

    package func open(_ config: EngineConfiguration) async throws -> Catalog {
        let folder = config.projectRoot.appending(path: "benchmarks/\(kind.rawValue)")
        func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let manifest = try Data(contentsOf: folder.appending(path: "SHA256SUMS"))
        guard digest(manifest) == kind.frozen else { throw Failure.evidence }
        for line in String(decoding: manifest, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count == 2, !fields[1].contains("/"),
                try digest(Data(contentsOf: folder.appending(path: String(fields[1])))) == fields[0]
            else { throw Failure.evidence }
        }
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        created = true
        child.executableURL = config.python
        child.arguments = ["-I", "-B", folder.appending(path: "server.py").path, root.path, seed]
        child.environment = ["LANG": "C"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        let ready = root.appending(path: "ready")
        for _ in 0..<240 where child.isRunning && !FileManager.default.fileExists(atPath: ready.path) {
            try await Task.sleep(for: .milliseconds(30))
        }
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: ready))
        guard child.isRunning, let port = URLComponents(string: catalog.origin)?.port,
            (1024...65535).contains(port),
            catalog.origin == "http://127.0.0.1:\(port)",
            catalog.tasks.count == kind.paths.count,
            Set(catalog.tasks.map(\.url)) == Set(kind.paths.map { catalog.origin + $0 }),
            Set(catalog.tasks.map(\.id)).count == kind.paths.count
        else { throw Failure.browser }
        for entry in catalog.tasks {
            guard entry.id.wholeMatch(of: /[a-f0-9]{20}/) != nil, !entry.goal.isEmpty, !entry.readOnly,
                (1...7).contains(entry.maxActions),
                (1...entry.maxActions).contains(entry.expectedWrites),
                (entry.followup != nil) == (entry.url == catalog.origin + "/proofs"),
                try entry.routed(), !entry.permits.isEmpty,
                entry.permits.allSatisfy({ permit in
                    if permit.verb == "click" { return permit.role == "button" && permit.value == nil }
                    guard permit.verb == "type", permit.role == "textbox", let value = permit.value,
                        !value.isEmpty, entry.goal.contains(value)
                    else { return false }
                    return true
                })
            else { throw Failure.target }
        }
        return catalog
    }

    package func score(_ entry: InteractionEntry) throws -> InteractionOutcome {
        guard child.isRunning, entry.id.wholeMatch(of: /[a-f0-9]{20}/) != nil else {
            throw Failure.browser
        }
        return try JSONDecoder().decode(
            InteractionOutcome.self, from: Data(contentsOf: root.appending(path: entry.id + ".json")))
    }

    package func close() async {
        guard created else { return }
        try? Data().write(to: root.appending(path: "finish"), options: .atomic)
        for _ in 0..<120 where child.isRunning { try? await Task.sleep(for: .milliseconds(30)) }
        if child.isRunning { child.terminate() }
        if !child.isRunning { try? FileManager.default.removeItem(at: root) }
    }
}
