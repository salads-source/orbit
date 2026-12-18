import Foundation
import InteractionSupport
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
    static let liveSuite = "--approve-one-luna-suite-usd-0.10"
    static let activeChecks = "--approve-luna-interactions-and-app-usd-0.05"
    static let luna = "gpt-6-luna"
    static let lunaInput = 0.125
    static let lunaOutput = 0.50
    static let usage = LunaUsage()
    static func trialProfile(_ name: String) -> Bool { [GeneralCheck.model, luna].contains(name) }
    private static var combinedCredential: CredentialSession?

    static func main() async {
        do {
            // The native and outcome checks return early. Retain the observed
            // task totals on failure as well, without logging prompts or keys.
            defer {
                if let summary = usage.summary {
                    FileHandle.standardError.write(Data((summary + "\n").utf8))
                }
            }
            let args = Array(CommandLine.arguments.dropFirst())
            #if DEBUG && ORBIT_OFFICE_TRIAL && ORBIT_PUBLIC_DAY
                if args == [HeldOutTrial.offline] {
                    try HeldOutChecks.run()
                    return
                }
                if args == [HeldOutTrial.paid] {
                    try await HeldOutTrial().run()
                    return
                }
                if args == ["--check-timebox"] {
                    try await InteractionTrial(
                        live: false, video: true, publicOnly: true,
                        standalone: [ListOutcome.random().site]
                    ).run()
                    return
                }
                if args == [EverydayCheck.outcomes] {
                    let session = CredentialSession()
                    session.reuseEnabled = true
                    combinedCredential = session
                    defer { session.lock(); combinedCredential = nil }
                    try await EverydayCheck().outcomeChecks()
                    return
                }
                if args == [EverydayCheck.nativeSession] {
                    let session = CredentialSession()
                    session.reuseEnabled = true
                    combinedCredential = session
                    defer { session.lock(); combinedCredential = nil }
                    try await EverydayCheck().native()
                    return
                }
                if args == ["--rehearse-native-session"] {
                    let outcome = try await PaperTrial.rehearse()
                    print(
                        "Offline synthetic transport · \(outcome.calls) replies · \(outcome.events) verified events"
                    )
                    return
                }
                if args == ["--check-appkit-free"] {
                    try await AppKitFree(consent: nil).run()
                    return
                }
                if args == ["--check-direction-page"] {
                    try await DirectionTrial().run(live: false)
                    return
                }
                if args == ["--check-everyday-pages"] {
                    try await InteractionTrial(
                        live: false, video: true, publicOnly: true,
                        standalone: InteractionSite.everyday()
                    ).run()
                    return
                }
                if args == [EverydayCheck.flag] || args == [EverydayCheck.recheck] {
                    let session = CredentialSession()
                    session.reuseEnabled = true
                    combinedCredential = session
                    defer { session.lock(); combinedCredential = nil }
                    try await EverydayCheck().run(extended: args == [EverydayCheck.recheck])
                    return
                }
            #endif
            #if DEBUG && ORBIT_OFFICE_TRIAL
                if args == ["--check-native-recording"] {
                    try await AppKitDispatch(live: false, video: true).run()
                    return
                }
                if args == ["--check-appkit-dispatch"] {
                    try await AppKitDispatch(live: false).run()
                    return
                }
                if args == ["--check-appkit-day"] {
                    try await AppKitDay(live: false).run()
                    return
                }
            #endif
            if args == [liveSuite] || args == [activeChecks] {
                // Each independent check reserves its own final call. Bounded
                // all-in totals in US cents are 4 + 1 + 3 + 2. No paid retry.
                let credential = CredentialSession()
                credential.reuseEnabled = true
                combinedCredential = credential
                defer { credential.lock(); combinedCredential = nil }
                var failed = false
                do { try await InteractionTrial(live: true).run() } catch Failure.evidence {
                    failed = true
                }
                do { try await NativeTrial(live: true).run() } catch Failure.evidence { failed = true }
                if args == [liveSuite] {
                    do { try await InteractionTrial(live: true, fresh: true).run() } catch Failure
                        .evidence
                    { failed = true }
                    try await SustainedTrial(live: true).run()
                }
                if failed { throw Failure.evidence }
                return
            }
            if args == [NativeTrial.paid] || args == [NativeTrial.preflight] {
                try await NativeTrial(live: args == [NativeTrial.paid]).run()
                return
            }
            if args == [SustainedTrial.paid] || args == [SustainedTrial.preflight] {
                try await SustainedTrial(live: args == [SustainedTrial.paid]).run()
                return
            }
            if args == [InteractionTrial.publicVideo] {
                try await InteractionTrial(live: true, video: true, publicOnly: true).run()
                return
            }
            if args == [InteractionTrial.recorded] || args == [InteractionTrial.cameraCheck] {
                try await InteractionTrial(live: args == [InteractionTrial.recorded], video: true).run()
                return
            }
            if args == [InteractionTrial.preflight] || args == [InteractionTrial.paid] {
                try await InteractionTrial(live: args == [InteractionTrial.paid]).run()
                return
            }
            if args == [BookQuestion.paid] || args == [BookQuestion.preflight] {
                try await BookQuestion().run(live: args == [BookQuestion.paid])
                return
            }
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

    static func approvedProfile(
        for origin: String = site, comparison: Bool = false, consent: LunaConsent? = nil
    ) async throws
        -> Provider
    {
        let lunaTrial = consent != nil
        guard !comparison || (!lunaTrial && origin == CatalogueCheck.origin) else {
            throw Failure.settings
        }
        let saved: Profile
        if let consent {
            try consent.revalidate(for: origin)
            saved = consent.settings.activeProfile
        } else {
            guard Brand.bundleIdentifier == "org.orbit.local",
                let bytes = UserDefaults.standard.persistentDomain(forName: Brand.bundleIdentifier)?[
                    "orbit.preferences.v1"] as? Data,
                let settings = try? PreferencesArchive.decode(bytes),
                settings.provider == .openai, !settings.localOnly, !settings.readOnly,
                !settings.excludedApps.contains("com.google.Chrome"),
                settings.sites.isEmpty || settings.sites.contains(origin), settings.masks[origin] == nil,
                let profile = settings.profiles[.openai]
            else { throw Failure.settings }
            saved = profile
        }
        guard
            saved.destination(.openai) == "https://api.openai.com/v1",
            saved.approvedEndpoint == saved.destination(.openai),
            comparison || (lunaTrial ? trialProfile(saved.model) : saved.model == GeneralCheck.model)
        else { throw Failure.settings }
        // The catalogue comparison has separately priced fixed arms. Other
        // experiments use the saved mini profile and its own approved rates.
        var profile = Profile()
        profile.model = comparison || lunaTrial ? luna : saved.model
        profile.approvedEndpoint = saved.approvedEndpoint
        profile.inputUsdPerMillion = lunaTrial ? lunaInput : comparison ? 0.1 : 0.75
        profile.outputUsdPerMillion = lunaTrial || comparison ? lunaOutput : 4.5
        let session = combinedCredential ?? CredentialSession()
        defer { if combinedCredential == nil { session.lock() } }
        guard let key = try? await session.get(profile.account(.openai)) else {
            throw Failure.credential
        }
        try consent?.revalidate(for: origin)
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
