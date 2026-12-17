import Foundation
import OrbitCore
import OrbitIPC
import OrbitKeychain

/// Opt-in developer smoke check. No alternate service, URL, model, goal,
/// action, profile or credential can be supplied on the command line.
@main @MainActor
enum OrbitOpenAICheck {
    enum Failure: Error {
        case arguments, settings, credential, browser, target, approval, evidence, timeout
    }

    static let site = "https://desk.orbit.invalid"
    static let goal = "Replace the search text with London, click Search, then click Load messages."
    static let result = "Two more sample messages"
    static let checked = ["type · VERIFIED", "click · VERIFIED", "click · VERIFIED"]
    static let paid = "--approve-three-paid-openai-steps"
    static let offline = "--rehearse"

    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args == [CatalogueCheck.local] || args == [CatalogueCheck.paid] {
                try await CatalogueCheck().run(live: args == [CatalogueCheck.paid])
                return
            }
            if args == [GeneralCheck.rehearsal] || args == [GeneralCheck.paid] {
                try await GeneralCheck(live: args == [GeneralCheck.paid]).run()
                return
            }
            if args == [BoardCheck.rehearsal] || args == [BoardCheck.paidGame] {
                try await BoardCheck(live: args == [BoardCheck.paidGame]).run()
                return
            }
            guard args == [offline] || args == [paid] else { throw Failure.arguments }
            let live = args == [paid]
            print(live ? "Live OpenAI check · three fixture steps" : "Loopback rehearsal · no spend")
            let provider = live ? try await approvedProfile() : nil
            try await check(provider)
            print("London search and delayed messages verified. Second window unchanged.")
        } catch {
            // Do not interpolate provider responses, IPC packets or credentials.
            let stage = (error as? Failure).map { String(describing: $0) } ?? "engine or provider"
            print("Check stopped at \(stage). No automatic retry.")
            exit(1)
        }
    }

    static func approvedProfile(for origin: String = site) async throws -> Provider {
        let comparison = origin == CatalogueCheck.origin
        guard Brand.bundleIdentifier == "org.orbit.local",
            let bytes = UserDefaults.standard.persistentDomain(forName: Brand.bundleIdentifier)?[
                "orbit.preferences.v1"] as? Data,
            let settings = try? PreferencesArchive.decode(bytes),
            settings.provider == .openai, !settings.localOnly, !settings.readOnly,
            !settings.excludedApps.contains("com.google.Chrome"),
            settings.sites.isEmpty || settings.sites.contains(origin), settings.masks[origin] == nil,
            let saved = settings.profiles[.openai],
            saved.destination(.openai) == "https://api.openai.com/v1",
            saved.approvedEndpoint == saved.destination(.openai),
            comparison || saved.model == "gpt-5.4-mini"
        else { throw Failure.settings }
        // The catalogue comparison has separately priced fixed arms. Other
        // experiments use the saved mini profile and its own approved rates.
        var profile = Profile()
        profile.model = comparison ? "gpt-6-luna" : saved.model
        profile.approvedEndpoint = saved.approvedEndpoint
        profile.inputUsdPerMillion = comparison ? 0.1 : 0.75
        profile.outputUsdPerMillion = comparison ? 0.5 : 4.5
        let session = CredentialSession()
        defer { session.lock() }
        guard let key = try? await session.get(profile.account(.openai)) else {
            throw Failure.credential
        }
        return try profile.configuration(.openai, key: key, localOnly: false)
    }

    static func check(_ provider: Provider?) async throws {
        let root = URL(fileURLWithPath: "/private/tmp/orbit-london-\(UUID().uuidString)")
        let files = FileManager.default
        try files.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let config = EngineConfiguration.local(testDirectory: root)
        let client = EngineClient { _ in }
        let witness = Process()
        func close() async {
            try? Data().write(to: root.appending(path: "finish"))
            for _ in 0..<80 where witness.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
            if witness.isRunning {
                witness.terminate()
                for _ in 0..<80 where witness.isRunning {
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
            await client.shutdown()
            if !witness.isRunning { try? files.removeItem(at: root) }
        }
        do {
            let first = try await client.start(config)
            guard first.tasks.isEmpty, !first.browserConnected else { throw Failure.target }
            witness.executableURL = config.python
            witness.arguments = [
                "-I", "-B", config.projectRoot.appending(path: "engine/tests/desktop_london.py").path,
                root.path, provider == nil ? "rehearsal" : "witness",
            ]
            try witness.run()
            let test = London(client: client, root: root, witness: witness)
            try await test.run(provider)
        } catch {
            await close()
            throw error
        }
        await close()
    }
}
