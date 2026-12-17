import Foundation
import InteractionSupport
import OrbitCore
import OrbitIPC

/// Only linked into the developer executable. The app has no recording switch.
struct TrialCamera {
    let base: URL
    let destination: URL
    let engine: EngineConfiguration
    let live: Bool

    init(root: URL, config: EngineConfiguration, live: Bool, directions: Bool = false) throws {
        guard !config.bundled, root.path.hasPrefix("/private/tmp/orbit-x-"),
            config.data.deletingLastPathComponent().path == root.path
        else { throw OrbitOpenAICheck.Failure.settings }
        let fm = FileManager.default
        let scratch = root.appendingPathComponent("engine")
        base = root.appendingPathComponent("film")
        let local = config.projectRoot.appendingPathComponent(".local")
        guard local.resolvingSymlinksInPath().path == local.standardizedFileURL.path else {
            throw OrbitOpenAICheck.Failure.settings
        }
        destination = local.appendingPathComponent("takes-" + UUID().uuidString)
        self.live = live
        for directory in [scratch, base, destination] {
            try fm.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
        }
        try fm.createSymbolicLink(
            at: scratch.appendingPathComponent(".venv"),
            withDestinationURL: config.engineDirectory.appendingPathComponent(".venv"))
        try fm.createSymbolicLink(
            at: scratch.appendingPathComponent("launch.py"),
            withDestinationURL: config.engineDirectory.appendingPathComponent(
                directions ? "tests/record_direction_trial.py" : "tests/record_interactions.py"))
        engine = EngineConfiguration(
            python: scratch.appendingPathComponent(".venv/bin/python"),
            data: config.data, socketPath: config.socketPath)
        FileHandle.standardError.write(Data("ORBIT_TAKES \(destination.lastPathComponent)\n".utf8))
    }

    func begin(_ site: InteractionSite) throws {
        guard site.name.range(of: "^[a-z0-9-]{1,40}$", options: .regularExpression) != nil else {
            throw OrbitOpenAICheck.Failure.target
        }
        let dir = base.appendingPathComponent(site.name)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let scope = ["name": site.name, "url": site.entry.url]
        try JSONEncoder().encode(scope).write(
            to: base.appendingPathComponent("current.json"), options: .atomic)
        try Data().write(to: dir.appendingPathComponent("events.jsonl"))
    }

    func action(_ site: InteractionSite, _ permit: InteractionPermit, source: DecisionSource?) throws {
        var event = ["verb": permit.verb, "label": permit.text]
        event["source"] = source?.rawValue
        event["value"] = permit.value
        try JSONEncoder().encode(event).write(
            to: base.appendingPathComponent(site.name).appendingPathComponent("permit.json"),
            options: .atomic)
    }

    func finish(_ site: InteractionSite, passed: Bool) throws {
        let dir = base.appendingPathComponent(site.name)
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("frames.jsonl").path)
        else {
            if site.name != "hours" { throw OrbitOpenAICheck.Failure.evidence }
            return
        }
        let titles = [
            "python": "Explore the Python tutorial", "shelf": "Find a bookshelf",
            "proofs": "Choose the recommended paper", "shelves": "File an archive",
            "rehearsals": "Compare room capacity", "workshops": "Shortlist workshops",
            "play": "Pilot four rounds", "todo": "Add two tasks in order",
            "form": "Fill a practice form", "catalogue": "Browse the travel catalogue",
            "search": "Search a public library",
            "rounds": "Prioritize room visits", "switches": "Enable a delayed input",
            "mystery": "Find a book from a clue",
        ]
        let result: [String: Any] = [
            "title": titles[site.name] ?? "Browser task",
            "site": site.fixture == nil
                ? (URL(string: site.origin)?.host() ?? "Public site") : "Local fixture",
            "goal": live ? site.entry.goal : "Read the visible text",
            "model": live ? "GPT-6 Luna" : "Offline rehearsal",
            "ended": Date().timeIntervalSince1970, "passed": passed,
        ]
        try JSONSerialization.data(withJSONObject: result).write(
            to: dir.appendingPathComponent("take.json"))
        try FileManager.default.moveItem(at: dir, to: destination.appendingPathComponent(site.name))
    }
}
