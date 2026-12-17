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
        let scope = [
            "name": site.name, "url": site.entry.url,
            "scope": site.listOutcome == nil ? "site" : "document",
        ]
        try JSONEncoder().encode(scope).write(
            to: base.appendingPathComponent("current.json"), options: .atomic)
        try Data().write(to: dir.appendingPathComponent("events.jsonl"))
    }

    func action(_ site: InteractionSite, _ event: InteractionDispatch) throws {
        try JSONEncoder().encode(event).write(
            to: base.appendingPathComponent(site.name).appendingPathComponent("permit.json"),
            options: .atomic)
    }

    func finish(_ site: InteractionSite, passed: Bool, approvals: [InteractionDispatch]) throws {
        let dir = base.appendingPathComponent(site.name)
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("frames.jsonl").path)
        else {
            if site.name != "hours" { throw OrbitOpenAICheck.Failure.evidence }
            return
        }
        let events = try Data(contentsOf: dir.appendingPathComponent("events.jsonl"))
        let attempts = try TrialAttribution(events: events, live: live)
        guard InteractionDispatch.matches(events, approvals: approvals),
            !passed || (live ? site.validInputCount(attempts.count) : attempts.count == 0)
        else {
            throw OrbitOpenAICheck.Failure.evidence
        }
        let limits: String
        if !live {
            limits = "The offline mock was allowed to inspect text only."
        } else if site.entry.readOnly {
            limits = "The harness supplied the public URL and a read-only question."
        } else if site.listOutcome != nil {
            limits =
                "The test opened a clean public practice list. Any of five names, including wrong choices, and Return were allowed in its input field. The final list determined the outcome."
        } else if site.fixture == nil {
            limits =
                "The harness supplied the public URL and allowed only the expected controls and values."
                + (site.name == "form" ? " Either edit could go first." : " The action order was fixed.")
        } else {
            limits =
                "The harness allowed all visible choices in this synthetic exercise, including incorrect ones."
                + (site.entry.permits.contains { $0.verb == "type" }
                    ? " Text input was limited to the supplied value." : "")
        }
        let restricted = (site.fixture == nil && site.listOutcome == nil) || attempts.ordered > 0
        let evidence = [
            "kind": live
                ? (restricted ? "restricted" : "model") : "script",
            "decision": live
                ? attempts.proposals
                : "The script requested a read-only inspection with the offline mock.",
            "limits": limits
                + (live && site.entry.followup != nil
                    ? " The test included a scripted follow-up question." : ""),
            "result": passed
                ? (live
                    ? "The recorded run passed its independent task checks."
                    : "The offline page inspection passed. No edits were tested.")
                : "The run ended without verifying the entire task.",
        ]
        let titles = [
            "python": "Explore the Python tutorial", "shelf": "Find a bookshelf",
            "proofs": "Choose the recommended paper", "shelves": "File an archive",
            "rehearsals": "Compare room capacity", "workshops": "Shortlist workshops",
            "play": "Pilot four rounds", "todo": "Add two tasks in order",
            "form": "Fill a practice form", "catalogue": "Browse the travel catalogue",
            "search": "Search a public library",
            "rounds": "Prioritize room visits", "switches": "Enable a delayed input",
            "mystery": "Find a book from a clue",
            "timebox": "Fit two jobs into a time budget",
        ]
        let result: [String: Any] = [
            "title": titles[site.name] ?? "Browser task",
            "site": site.fixture == nil
                ? (URL(string: site.origin)?.host() ?? "Public site") : "Local fixture",
            "goal": live ? site.entry.goal : "Read the visible text",
            "model": live ? "GPT-6 Luna" : "Offline rehearsal",
            "evidence": evidence,
            "ended": Date().timeIntervalSince1970, "passed": passed,
        ]
        try JSONSerialization.data(withJSONObject: result).write(
            to: dir.appendingPathComponent("take.json"))
        try FileManager.default.moveItem(at: dir, to: destination.appendingPathComponent(site.name))
    }
}
