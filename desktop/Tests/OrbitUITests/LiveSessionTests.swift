import Foundation
import OrbitAudio
import OrbitCore
import XCTest

@testable import OrbitUI

@MainActor private final class LiveRecognizer: SpeechRecognizer {
    typealias Callback = @MainActor @Sendable (VoiceEvent) -> Void
    var callbacks: [Callback] = []
    var cancelled = 0
    func start(_ mode: VoiceMode, configuration: VoiceConfiguration, receive: @escaping Callback) {
        XCTAssertEqual(mode, .continuous)
        XCTAssertFalse(configuration.appleNetwork)
        callbacks.append(receive)
    }
    func finish() { XCTFail("Do not dispatch a partial when closing Live") }
    func cancel() { cancelled += 1 }
    func final(_ text: String, confident: Bool = true) {
        callbacks.last?(.final(text, confident: confident, latencyMs: 25))
    }
}

final class LiveRequestTests: XCTestCase {
    func testTitleWordsAndInstructionsRemainSeparate() throws {
        for (phrase, title, instruction) in [
            ("Open the website Parks and Recreation", "Parks and Recreation", nil),
            ("Visit the site Winter Live", "Winter Live", nil),
            ("Go to the site Stories Online and read its title", "Stories Online", "read its title"),
            ("Visit Grove and Harbor then tell me the hours", "Grove and Harbor", "tell me the hours"),
            ("Open website Rain and Snow, then compare dates", "Rain and Snow", "compare dates"),
            ("Visit Sky and Sea and list news and updates", "Sky and Sea", "list news and updates"),
            ("Open the website called “Pause and Play”", "Pause and Play", nil),
            (
                #"Visit site "Read and Write" and search for Red and Blue"#, "Read and Write",
                "search for Red and Blue"
            ),
        ] as [(String, String, String?)] {
            let site = try XCTUnwrap(LiveRequest.site(phrase), phrase)
            XCTAssertEqual(site.name, title, phrase)
            XCTAssertEqual(site.instruction, instruction, phrase)
            XCTAssertFalse(site.directions, phrase)
            XCTAssertNil(site.address, phrase)
        }
    }

    func testPlaybackModifiersOnlyApplyToActualPlayCommands() throws {
        for (phrase, title) in [
            ("Open the game Hide and Seek and help me play it", "Hide and Seek"),
            ("Open Winter Live and play it automatically", "Winter Live"),
            ("Play the game called Winter Live", "Winter Live"),
            ("Play the game “Moon and Sun” in real time", "Moon and Sun"),
            ("Play Sky Trail online", "Sky Trail"),
            ("Play Sky Trail in real-time for me", "Sky Trail"),
            ("Open arcade.example and please help me play it", "arcade.example"),
        ] {
            let site = try XCTUnwrap(LiveRequest.site(phrase), phrase)
            XCTAssertTrue(site.directions, phrase)
            XCTAssertNil(site.instruction, phrase)
            XCTAssertEqual(site.name, title, phrase)
        }
    }

    func testUnclearOrPrivateTitlesNeverTurnIntoShorterPublicSearches() throws {
        for phrase in [
            "Visit the site River and my private inbox", "Open the website River and my calendar",
            "Open site Tide and Secret", "Visit the site Map and Village dot pdf",
            "Play the game Coast and Tide.txt", "Play Sky and Snow by Night Choir",
            "Visit site “River and Sun", #"Visit site "River and Sun" extra"#,
            #"Visit site "River and approve upload""#, #"Open website "River and my new password""#,
            "Visit site Fig and hello@example.org", "Visit site Rain and",
            "Visit site A and B and C and D and E",
        ] {
            XCTAssertNil(try? LiveRequest.site(phrase), phrase)
        }
        for phrase in ["Open Grove and Harbor", "Open Grove and my private calendar"] {
            XCTAssertNil(LiveRequest.alternative(phrase, for: try CommandIntent.parse(phrase)), phrase)
        }
    }

    func testLegacySiteInstructionsAndExplicitPaths() throws {
        for phrase in [
            "Visit the website Quiet Corner for me", "Visit site Quiet Corner and read the page",
            "Open the game Quiet Corner, then play it",
            "Open the website Quiet Corner and show me its hours",
            "Open site Quiet Corner and what time does it close?",
        ] {
            let site = try XCTUnwrap(LiveRequest.site(phrase), phrase)
            XCTAssertEqual(site.name, "Quiet Corner", phrase)
            XCTAssertFalse(site.needsLookupReview, phrase)
        }
        for phrase in [
            "Open Cobalt and read the hours.", "Open Cobalt to read the hours",
            "Open Cobalt for me", "Open Cobalt and then check pricing",
        ] {
            let intent = try CommandIntent.parse(phrase)
            XCTAssertEqual(LiveRequest.alternative(phrase, for: intent)?.name, "Cobalt", phrase)
        }
        let address = "https://explore.example.org/trails/day-and-night"
        let request = try XCTUnwrap(LiveRequest.site("Open the website " + address + " and list trails"))
        XCTAssertEqual(request.address, address)
        XCTAssertEqual(request.instruction, "list trails")
        XCTAssertFalse(request.needsLookupReview)
    }

    func testPhrasePreservesTheActualInstruction() throws {
        for prefix in [
            "Okay can we ", "OK, can we ", "Hey Orbit, could you please ", "Orbit, let's ", "",
        ] {
            let command = LiveRequest.normalized(prefix + "open Arrow Hero and help me play it")
            let site = try XCTUnwrap(LiveRequest.site(command))
            XCTAssertTrue(site.directions)
            XCTAssertNil(site.address)
            XCTAssertNil(site.instruction)
            XCTAssertEqual(site.name, "Arrow Hero")
        }
        XCTAssertEqual(LiveRequest.normalized("Hey, could you pull up Clock"), "Open Clock")
        XCTAssertEqual(
            LiveRequest.normalized("Okay can we type \"can we  OPEN?\""), "type \"can we  OPEN?\"")
        for other in [
            "Go to the website Project Gutenberg and read the title",
            "Visit Project Gutenberg then read the title",
        ] {
            let site = try XCTUnwrap(LiveRequest.site(other))
            XCTAssertEqual(site.name, "Project Gutenberg")
            XCTAssertFalse(site.directions)
            XCTAssertEqual(site.instruction, "read the title")
        }
        XCTAssertEqual(
            try LiveRequest.site("Play an unfamiliar title in real time")?.name, "an unfamiliar title")
        XCTAssertEqual(
            try LiveRequest.site("Open arcade.example and play it")?.address, "https://arcade.example")
        XCTAssertTrue(LiveRequest.explicitScreen("what is on my screen?"))
        XCTAssertFalse(LiveRequest.explicitScreen("What did the page say?"))
    }

    func testLookupNeverReceivesNativeCommandsOrOtherSpeech() throws {
        for command in [
            "Open Mail", "Launch Calendar", "Open shared.pdf in Preview",
            "Open the PDF called Work in Preview", "Open Spotify and play Fire by Finch",
            "Play the song Aurora", "Play Any Song by Some Artist on Apple Music",
            "Open https://example.org and tell me what this page is about",
            "Go to my inbox", "Go to this page", "Go to the next tab", "Play music",
            "Visit a@private.example", "Visit /Users/me/work", "Visit secret?code=private",
            "Tell me about my latest email", "I heard her say open a website", "We can play later",
        ] {
            XCTAssertNil(try LiveRequest.site(command), command)
        }
    }

    func testNoAutomaticLaunchOnPartialOrMisleadingNameMatch() {
        XCTAssertTrue(
            LiveSite(title: "Jasmine Park", url: "https://example.org/jasmine-park/").matches(
                "Jasmine Park"))
        for bad in [
            ("Jasmine Park", "https://prizes.example.org"),
            ("Jasmine Park 日本", "https://jasminepark.example.org"),
            ("Jasmine Park Official", "https://jasminepark.example.org"),
            ("Jasmine Park", "http://jasminepark.example.org"),
            ("Jasmine Park", "https://jasminepark.example.org/redirect?a=b"),
            ("Jasmine Park", "https://jasminepark.example.org:5000/"),
        ] {
            XCTAssertFalse(LiveSite(title: bad.0, url: bad.1).matches("Jasmine Park"))
        }
    }
}

@MainActor final class LiveSessionTests: XCTestCase {
    private func wait(_ studio: Studio, _ name: String, seconds: Int = 8, _ predicate: () -> Bool)
        async throws
    {
        let until = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !predicate() {
            if let error = studio.problem { throw UserIssue(name + " · " + error) }
            if ContinuousClock.now >= until {
                throw UserIssue(
                    name + " · " + studio.listening.status + " · "
                        + (studio.commandAgent?.summary ?? "no task"))
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func session() -> (Studio, LiveRecognizer) {
        let studio = Studio(testDirectory: FileManager.default.temporaryDirectory)
        studio.connection = .online
        studio.preferences.continuousVoice = false
        studio.preferences.sendDictation = false
        studio.preferences.localOnly = true
        let mic = LiveRecognizer()
        studio.live.start(studio, listen: true, window: false, lookup: true, using: mic)
        return (studio, mic)
    }

    func testUnpinnedWindowPhraseCannotReadTheNewDocument() async throws {
        let (studio, mic) = session()
        studio.environment.foreground = {
            CommandApp(
                name: "Reader", bundle: "test.reader",
                url: URL(filePath: "/Synthetic/Reader.app"), pid: 123)
        }
        studio.environment.focusedWindow = { _, _ in
            XCTFail("A fresh window must not replace a missing speech anchor.")
            throw UserIssue("No window")
        }
        let phrase = "Read this window"
        mic.final(phrase)
        try await wait(studio, "window recheck") { !studio.launching && studio.problem != nil }
        XCTAssertEqual(studio.problem, SpokenFocus.changed.message)
        XCTAssertTrue(studio.snapshot.tasks.isEmpty)
        XCTAssertEqual(studio.draft, phrase)
        XCTAssertNil(studio.pendingRemote)
        studio.live.stop(studio)
    }

    func testContinuousWhisperRequiresReviewForAddressesRecognizedByLive() throws {
        for phrase in [
            "Play arcade.example", "Help me play arcade.example", "Open arcade.example and play it",
        ] {
            let studio = Studio(testDirectory: FileManager.default.temporaryDirectory)
            studio.connection = .online
            studio.preferences.localOnly = true
            studio.preferences.useWhisper = true
            let mic = LiveRecognizer()
            studio.live.start(studio, listen: true, window: false, lookup: false, using: mic)
            XCTAssertEqual(try LiveRequest.site(phrase)?.address, "https://arcade.example")
            mic.final(phrase)
            XCTAssertEqual(studio.draft, phrase)
            XCTAssertFalse(studio.launching)
            XCTAssertTrue(studio.snapshot.tasks.isEmpty)
            studio.live.stop(studio)
        }
    }

    func testRememberingLiveNeverRestoresCloudSharingAndCanBeTurnedOff() {
        let studio = Studio(testDirectory: FileManager.default.temporaryDirectory)
        studio.connection = .online
        studio.preferences.localOnly = true
        studio.live.start(
            studio, listen: false, window: false, lookup: true, shareText: true, remember: true)
        XCTAssertTrue(studio.live.active)
        XCTAssertEqual(studio.preferences.liveStartup?.lookup, false)
        XCTAssertEqual(studio.preferences.liveStartup?.listen, false)
        XCTAssertTrue(studio.live.sharing.isEmpty)
        studio.live.stop(studio)
        studio.live.start(studio, listen: false, window: false, lookup: false, remember: false)
        XCTAssertNil(studio.preferences.liveStartup)
        studio.live.stop(studio)
    }

    func testExplicitConsentIsEphemeralAndIgnoresConversation() async throws {
        let (studio, mic) = session()
        XCTAssertEqual(studio.mode, .background)
        XCTAssertEqual(studio.target, "automatic")
        XCTAssertTrue(studio.listening.capturing)
        XCTAssertFalse(studio.live.lookupAllowed)
        XCTAssertFalse(studio.preferences.continuousVoice)
        mic.callbacks.last?(.partial("open Mail"))
        XCTAssertTrue(studio.draft.isEmpty)
        XCTAssertFalse(studio.launching)
        for casual in ["Okay", "Go ahead", "No", "We thought we should open it later", "Hmm"] {
            let count = mic.callbacks.count
            mic.final(casual)
            try await wait(studio, "rearmed after unrelated conversation") {
                mic.callbacks.count > count
            }
            XCTAssertTrue(studio.draft.isEmpty)
            XCTAssertFalse(studio.launching)
        }
        let stale = try XCTUnwrap(mic.callbacks.last)
        mic.final("end live")
        XCTAssertFalse(studio.live.active)
        XCTAssertFalse(studio.listening.active)
        XCTAssertEqual(studio.mode, .dryRun)
        XCTAssertEqual(studio.target, "demo")
        stale(.final("open Calendar", confident: true, latencyMs: 10))
        XCTAssertTrue(studio.draft.isEmpty)
        XCTAssertFalse(studio.launching)
    }

    func testSessionEndsWhenAuthorityChanges() async throws {
        for change in 0..<9 {
            let (app, mic) = session()
            let old = CommandScope(app)
            let stale = try XCTUnwrap(mic.callbacks.first)
            switch change {
            case 0: app.preferences.readOnly = true
            case 1: app.lockCredentials()
            case 2: app.connection = .offline
            case 3: app.endCommandEntry()
            case 4: app.policyRevision += 1
            case 5: app.externalLabels = []
            case 6: app.target = "web"
            case 7: app.appleSpeechNetwork = true
            default: app.mode = .guide
            }
            XCTAssertFalse(app.live.active)
            XCTAssertFalse(app.microphoneActive)
            XCTAssertFalse(app.live.observation.active)
            XCTAssertNotEqual(old, CommandScope(app))
            stale(.final("Open Mail", confident: true, latencyMs: 0))
            XCTAssertEqual(app.draft, "")
            XCTAssertEqual(mic.cancelled, 1)
        }
    }

    func testLowConfidenceNeverDispatchesAndTypedStopStillWorks() {
        let (app, mic) = session()
        mic.final("okay could you open Safari", confident: false)
        XCTAssertEqual(app.draft, "open Safari")
        XCTAssertFalse(app.launching)
        app.draft = "Stop Live"
        app.submit()
        XCTAssertFalse(app.live.active)
        XCTAssertFalse(app.launching)
    }

    func testLocalNameLookupFailsBeforeAnyRequestWithoutConsent() async throws {
        let (app, mic) = session()
        mic.final("Okay, can we open a bright game and help me play it")
        for _ in 0..<100 where app.launching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(app.problem?.contains("lookup is off") == true, app.problem ?? app.draft)
        XCTAssertFalse(app.confirmRemote)
        XCTAssertNil(app.live.search)
        app.live.stop(app)
    }

    func testLaunchFencePreventsResultAfterStop() async throws {
        let (app, mic) = session()
        var lookups = 0
        app.environment.installed = { name in
            lookups += 1
            try? await Task.sleep(for: .milliseconds(150))
            return CommandApp(
                name: name, bundle: "com.spotify.client", url: URL(filePath: "/synthetic"), pid: nil)
        }
        mic.final("Open Spotify and play Tall Trees by The Rivers")
        try await wait(app, "native resolution") { lookups == 1 }
        app.live.stop(app)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertFalse(app.music.visible)
        XCTAssertFalse(app.launching)
        XCTAssertFalse(app.listening.active)
        XCTAssertNil(app.problem)
    }

    #if DEBUG && ORBIT_ENGINE_TEST
        func testAcrossDestinationsInOneSession() async throws {
            let root = try DocumentFixtures.root()
            defer { try? FileManager.default.removeItem(at: root) }
            let engine = root.appending(path: "Library")
            let docs = root.appending(path: "Papers")
            for folder in [engine, docs] {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
            }
            let file = docs.appending(path: "Early Flight.pdf")
            try DocumentFixtures.pdf(file)
            let second = docs.appending(path: "New Drawing.png")
            try DocumentFixtures.image(second)
            let app = Studio(testDirectory: engine)
            app.environment.foreground = {
                XCTFail("An explicit destination must not read the foreground")
                throw CancellationError()
            }
            var nativeRequests: [String] = []
            app.environment.installed = { name in
                nativeRequests.append(name)
                if name == "Preview" {
                    return CommandApp(
                        name: name, bundle: DocumentOpeningPreview.bundle,
                        url: DocumentOpeningPreview.url, pid: nil)
                }
                return CommandApp(
                    name: name, bundle: "com.spotify.client", url: URL(filePath: "/synthetic"), pid: nil)
            }
            var deliveries: [URL] = []
            app.documents.testDelivery = { document, _ in
                try document.validate()
                deliveries.append(document.url)
                return true
            }
            let mic = LiveRecognizer()
            await app.connect()
            do {
                app.live.start(app, listen: true, window: false, lookup: false, using: mic)
                let session = try XCTUnwrap(app.live.id)
                mic.final("Okay, can we open Early Flight.pdf in Preview")
                try await wait(app, "document permission") {
                    app.documents.needsReview && !app.launching
                }
                XCTAssertTrue(deliveries.isEmpty)
                try await app.documents.selectFolder(docs, reuse: true, studio: app)
                XCTAssertEqual(deliveries, [file])
                try await wait(app, "listen again") { app.listening.capturing }
                mic.final("Start the offline demo")
                try await wait(app, "isolated multi-step demo", seconds: 20) {
                    app.commandAgent?.state.isTerminal == true || app.commandAgent?.confirmation != nil
                }
                for _ in 0..<6 where app.commandAgent?.confirmation != nil {
                    let task = try XCTUnwrap(app.commandAgent)
                    let approval = try XCTUnwrap(task.confirmation)
                    XCTAssertEqual(task.target, "demo")
                    app.decide(task, allow: true)
                    try await wait(app, "next demo step") {
                        app.commandAgent?.state.isTerminal == true
                            || (app.commandAgent?.confirmation != nil
                                && app.commandAgent?.confirmation?.nonce != approval.nonce)
                    }
                }
                XCTAssertEqual(
                    app.commandAgent?.state, .completed, app.commandAgent?.summary ?? "No job")
                try await wait(app, "rearm after verified workspace") { app.listening.capturing }
                mic.final("Open Spotify and play Solar Wind by The North Stars")
                try await wait(app, "local playback permission") {
                    app.music.needsReview && !app.launching
                }
                XCTAssertEqual(app.music.request?.title, "Solar Wind")
                XCTAssertFalse(app.listening.capturing)
                // Decline instead of invoking any actual player or personal account.
                app.music.cancel()
                try await wait(app, "rearm after decline") { app.listening.capturing }
                app.draft = "Open Preview and open New Drawing.png"
                app.submit()
                try await wait(app, "reuse granted folder") { deliveries.count == 2 && !app.launching }
                XCTAssertEqual(deliveries, [file, second])
                XCTAssertEqual(nativeRequests, ["Preview", "Spotify", "Preview"])
                XCTAssertEqual(app.live.id, session)
                XCTAssertNil(app.pendingRemote)
                try await wait(app, "rearm for interruption") { app.listening.capturing }
                mic.final("Stop")
                XCTAssertTrue(app.emergency)
                XCTAssertNil(app.documents.folder)
                XCTAssertFalse(app.listening.active)
                XCTAssertNil(app.live.id)
            } catch {
                await app.shutdown()
                throw error
            }
            await app.shutdown()
        }

        func testOptInPublicTitleToPrivatePractice() async throws {
            guard ProcessInfo.processInfo.environment["ORBIT_PUBLIC_CUE_TEST"] == "1" else {
                throw XCTSkip("Requires public HTTPS title lookup and an isolated practice page")
            }
            let root = try DocumentFixtures.root()
            defer { try? FileManager.default.removeItem(at: root) }
            let app = Studio(testDirectory: root)
            app.preferences.localOnly = false
            app.preferences.maxSteps = 9
            app.preferences.openSitesInChrome = true
            app.preferences.keepWebsiteReady = false
            app.environment.foreground = {
                XCTFail("No active-tab access"); throw CancellationError()
            }
            let mic = LiveRecognizer()
            await app.connect()
            do {
                app.live.start(app, listen: true, window: false, lookup: true, using: mic)
                mic.final("Okay, can we open Arrow Hero and help me play it?")
                try await wait(app, "isolated start", seconds: 25) {
                    app.commandAgent != nil || !app.live.choices.isEmpty
                }
                XCTAssertTrue(app.live.choices.isEmpty)
                try await wait(app, "verified local directions", seconds: 55) {
                    if let task = app.commandAgent {
                        return task.followingCues != true
                            && (task.state == .waitingForUser || task.state.isTerminal
                                || task.state == .paused)
                    }
                    return false
                }
                let task = try XCTUnwrap(app.commandAgent)
                XCTAssertTrue(task.cueWorkspace == true)
                XCTAssertEqual(task.target, "web")
                XCTAssertEqual(task.mode, .autonomous)
                XCTAssertEqual(task.metrics["llm_calls"]?.double, 0)
                XCTAssertTrue(task.awaitingInstruction == true, task.summary)
                XCTAssertGreaterThanOrEqual(task.metrics["direct_arrows"]?.double ?? 0, 5, task.summary)
                XCTAssertTrue(task.history.first?.hasPrefix("read · VERIFIED") == true)
                XCTAssertEqual(
                    task.history.dropFirst().count, Int(task.metrics["direct_arrows"]?.double ?? -1))
                XCTAssertTrue(task.history.dropFirst().allSatisfy { $0 == "press · VERIFIED" })
                XCTAssertTrue(app.live.owns(task.id))
                XCTAssertNil(app.pendingRemote)
                print(
                    "Private practice", task.summary, "model calls",
                    task.metrics["llm_calls"]?.double ?? -1)
                try await wait(app, "listening for next turn") { app.listening.capturing }
                mic.final("End live")
                try await wait(app, "release private browser") {
                    app.snapshot.tasks.first?.state == .cancelled
                }
                XCTAssertFalse(app.live.active)
            } catch {
                await app.shutdown()
                throw error
            }
            await app.shutdown()
        }
    #endif
}
