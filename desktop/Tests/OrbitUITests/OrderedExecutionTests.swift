import OrbitCore
import SwiftUI
import XCTest

@testable import OrbitUI

@MainActor final class OrderedExecutionTests: XCTestCase {
    func testEmailAliasesOnlyAcceptVerifiedSystemMailIdentity() async throws {
        let studio = makeStudio()
        var names: [String] = []
        studio.environment.installed = { name in
            names.append(name)
            return CommandApp(
                name: name, bundle: "com.apple.mail",
                url: CommandEnvironment.mailURL, pid: 42)
        }
        let proposal = try OrderedCommand(destinations: [
            .application(name: "my inbox", instruction: nil)
        ])
        XCTAssertTrue(studio.beginDestinations(proposal, preview: false))
        try await settle(studio)
        XCTAssertEqual(studio.destinations?.phase, .completed)
        XCTAssertEqual(names, ["Mail"])
        XCTAssertFalse(studio.canShowRunningApplication)
        for fake in [
            CommandApp(
                name: "Mail", bundle: "org.test.lookalike", url: CommandEnvironment.mailURL, pid: 42),
            CommandApp(
                name: "Mail", bundle: "com.apple.mail", url: URL(fileURLWithPath: "/Fake.app"), pid: 42),
        ] {
            studio.environment.installed = { _ in fake }
            do {
                _ = try await studio.environment.named("email")
                XCTFail("Accepted an unverified app identity")
            } catch { XCTAssertTrue(error.localizedDescription.contains("Apple Mail")) }
        }
    }
    private func makeStudio() -> Studio {
        let studio = Studio(
            testDirectory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        studio.preferences.onboarded = true
        studio.preferences.startMode = .background
        studio.connection = .online
        studio.newAgent()
        studio.environment.foreground = {
            XCTFail("No sequence may follow a change of foreground.")
            throw UserIssue("Unexpected foreground")
        }
        return studio
    }

    private func settle(_ studio: Studio) async throws {
        for _ in 0..<200 where studio.launching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(studio.launching)
    }

    private let command = "In Calculator, read the display, then open example.org and summarise the page"

    func testPreviewIsLocalAndRestrictedRouteFailsBeforeAnyOtherStep() {
        let studio = makeStudio()
        studio.mode = .dryRun
        studio.preferences.provider = .openai
        studio.preferences.localOnly = false
        studio.draft = command
        studio.submit()
        XCTAssertTrue(studio.routePreview?.contains("Calculator → example.org") == true)
        XCTAssertFalse(studio.confirmRemote)
        XCTAssertFalse(studio.launching)
        XCTAssertNil(studio.destinations)
        XCTAssertEqual(studio.draft, command)
        studio.mode = .background
        studio.connection = .offline
        studio.preferences.sites = ["https://allowed.test"]
        studio.connection = .online
        studio.submit()
        XCTAssertFalse(studio.launching)
        XCTAssertTrue(studio.problem?.contains("allowlist") == true)
        XCTAssertNil(studio.destinations)
    }

    func testNamedApplicationResolutionIsSeparateAndMissingAccessStopsBeforeSecondRoute() async throws {
        let studio = makeStudio()
        studio.environment.installed = { name in
            XCTAssertEqual(name, "Calculator")
            return CommandApp(
                name: name, bundle: "test.calculator", url: URL(fileURLWithPath: "/Synthetic.app"),
                pid: 42)
        }
        studio.environment.focusedWindow = { _, _ in
            throw UserIssue("Allow Accessibility in Permissions.")
        }
        studio.draft = command
        studio.submit()
        studio.foregroundChanged()
        try await settle(studio)
        XCTAssertTrue(studio.problem?.contains("Accessibility") == true)
        XCTAssertEqual(studio.destinations?.index, 0)
        XCTAssertEqual(studio.destinations?.phase, .stopped)
        XCTAssertNil(studio.destinations?.current)
        XCTAssertNil(studio.pendingRemote)
        XCTAssertNil(studio.activeCommand)
    }

    func testRemoteReviewContainsOnlyCurrentStepAndCancellingItClearsTheQueue() async throws {
        let studio = makeStudio()
        studio.preferences.localOnly = false
        studio.preferences.provider = .openai
        studio.draft = "Open one.test and ask about the title, then in Calculator, read the total"
        studio.submit()
        try await settle(studio)
        XCTAssertTrue(studio.confirmRemote)
        XCTAssertEqual(studio.pendingRemote?.route?.goal, "ask about the title")
        XCTAssertEqual(studio.pendingRemote?.draft, "")
        XCTAssertTrue(studio.remoteTarget.contains("one.test"))
        XCTAssertFalse(studio.remoteTarget.contains("Calculator"))
        XCTAssertEqual(studio.destinationConsent, "Step 1 of 2 only. ")
        studio.declineRemote()
        XCTAssertNil(studio.pendingRemote)
        XCTAssertFalse(studio.confirmRemote)
        XCTAssertEqual(studio.destinations?.phase, .stopped)
        XCTAssertNil(studio.destinations?.current)
        studio.submit(allowRemote: true)
        XCTAssertFalse(studio.launching)
        XCTAssertNil(studio.activeCommand)
    }

    func testChangeOfSettingsDuringRemoteReviewRetiresBothStepAndSequence() async throws {
        let studio = makeStudio()
        studio.preferences.localOnly = false
        studio.preferences.provider = .openai
        studio.draft = "Open a.test and read the page, then open b.test and read the page"
        studio.submit()
        try await settle(studio)
        XCTAssertTrue(studio.confirmRemote)
        studio.preferences.localOnly = true
        XCTAssertFalse(studio.confirmRemote)
        XCTAssertNil(studio.pendingRemote)
        XCTAssertNil(studio.orderedRun)
        XCTAssertNil(studio.destinations?.current)
        studio.submit(allowRemote: true)
        XCTAssertFalse(studio.launching)
        XCTAssertNil(studio.activeCommand)
    }

    func testStopDuringLookupNeverContinuesToLaterDestination() async throws {
        let studio = makeStudio()
        studio.preferences.localOnly = false
        studio.preferences.provider = .openai
        var continuation: CheckedContinuation<CommandApp, Never>?
        studio.environment.installed = { _ in await withCheckedContinuation { continuation = $0 } }
        studio.draft = "Open Calculator, then open a.test and read the page"
        studio.submit()
        for _ in 0..<100 where continuation == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(continuation)
        XCTAssertTrue(studio.controlPhrase("Cancel"))
        XCTAssertFalse(studio.launching)
        XCTAssertTrue(studio.canDispatch)
        // A later command can begin while AppKit is still resolving the
        // old request. The stale callback must never update its presentation.
        studio.launching = true
        continuation?.resume(
            returning: CommandApp(
                name: "Calculator", bundle: "test.calculator",
                url: URL(fileURLWithPath: "/Controller.app"), pid: 123))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(studio.launching)
        XCTAssertNil(studio.routePreview)
        studio.launching = false
        try await settle(studio)
        XCTAssertEqual(studio.destinations?.phase, .stopped)
        XCTAssertFalse(studio.confirmRemote)
        XCTAssertNil(studio.activeCommand)
    }

    func testInspectPreservesReviewAndDismissingClearsOnlyTheLaterGrant() async throws {
        let studio = makeStudio()
        studio.environment.installed = { _ in
            CommandApp(name: "Mail", bundle: "com.apple.mail", url: CommandEnvironment.mailURL, pid: 42)
        }
        let request = "Open Mail, then find a document in Downloads"
        let review = try XCTUnwrap(studio.startInquiry(request))
        review.configure(
            try TaskOutline(
                steps: [
                    .init(tool: .application, target: "Mail"), .init(tool: .files, target: "document"),
                ], userText: request))
        studio.runOutline(review)
        XCTAssertTrue(studio.keepReviewVisible)
        studio.open(.agents)
        try await settle(studio)
        let run = try XCTUnwrap(studio.destinations)
        XCTAssertTrue(studio.keepReviewVisible)
        XCTAssertEqual(run.reviewStatus, .folder)
        XCTAssertTrue(run.entries[0].verified)
        XCTAssertTrue(studio.inquiry?.precedingRun === run)
        studio.endCommandEntry()
        XCTAssertFalse(studio.keepReviewVisible)
        XCTAssertEqual(run.reviewStatus, .cleared)
        XCTAssertTrue(run.entries[0].verified)
        XCTAssertNil(studio.inquiry)
    }

    func testRetriesTokensCostsAndTimeCarryAcrossTasks() throws {
        var settings = Preferences()
        settings.maxCostUsd = 0.7
        settings.maxSteps = 12
        settings.maxTokens = 160
        settings.ttlMinutes = 1
        let now = ContinuousClock.now
        var budget = SequenceBudget(settings, now: now)
        var usage: [String: JSONValue] = [
            "steps_used": .int(3), "combined_model_calls": .int(3), "combined_tokens": .int(80),
            "missing_usage": .int(0), "combined_estimated_cost_usd": .number(0.25), "retries": .int(1),
        ]
        try budget.consume(usage)
        XCTAssertEqual(budget.limits.maxCostUsd ?? 0, 0.45, accuracy: 0.000001)
        XCTAssertEqual(budget.limits.maxSteps, 9)
        XCTAssertEqual(budget.limits.maxRetries, 1)
        XCTAssertEqual(budget.limits.maxTokens, 80)
        XCTAssertEqual(try budget.remainingSeconds(at: now.advanced(by: .seconds(10))), 50)
        XCTAssertThrowsError(try budget.remainingSeconds(at: now.advanced(by: .seconds(60))))
        var incomplete = usage
        incomplete["missing_usage"] = .int(1)
        XCTAssertThrowsError(try budget.consume(incomplete))
        incomplete.removeValue(forKey: "missing_usage")
        XCTAssertThrowsError(try budget.consume(incomplete))
        usage.removeValue(forKey: "combined_estimated_cost_usd")
        XCTAssertThrowsError(try budget.consume(usage))
        usage["combined_estimated_cost_usd"] = .number(0.1)
        try budget.consume(usage)
        XCTAssertThrowsError(try budget.remainingSeconds(at: now))
    }

    #if ORBIT_ENGINE_TEST
        func testCommandBarProgressFitsInBothAppearances() async throws {
            _ = NSApplication.shared
            for dark in [false, true] {
                let studio = makeStudio()
                let parsed = try XCTUnwrap(OrderedCommand.parse(command))
                let series = DestinationRun(parsed, studio: studio)
                studio.destinations = series
                if dark { series.finish("Allow Accessibility in Permissions.") }
                let content = CommandBar(studio)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, dark ? .dark : .light)
                let view = NSHostingView(rootView: content)
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 646, height: 280),
                    styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = view
                try await Task.sleep(for: .milliseconds(70))
                let size = view.fittingSize
                XCTAssertEqual(size.width, 646, accuracy: 1)
                XCTAssertGreaterThan(size.height, 125)
                XCTAssertLessThan(size.height, 320)
                window.setContentSize(size)
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                XCTAssertGreaterThan(data.count, 500)
                if ProcessInfo.processInfo.environment["ORBIT_SEQUENCE_RENDERS"] == "1" {
                    let path = URL(filePath: #filePath).deletingLastPathComponent()
                        .deletingLastPathComponent().deletingLastPathComponent()
                        .appending(path: ".build/sequence-\(dark ? "dark" : "light").png")
                    try data.write(to: path, options: .atomic)
                }
                window.contentView = nil
            }
        }
    #endif
}
