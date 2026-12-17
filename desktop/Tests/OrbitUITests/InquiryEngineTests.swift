#if ORBIT_ENGINE_TEST || ORBIT_APPLE_MODEL_TEST
    import AppKit
    import Foundation
    import OrbitCore
    import SwiftUI
    import XCTest
    @testable import OrbitUI

    @MainActor final class InquiryEngineTests: XCTestCase {
        private func fixture(_ work: (Studio, URL) async throws -> Void) async throws {
            let fm = FileManager.default
            let root = URL(filePath: "/private/tmp/orbit-finding-\(UUID().uuidString)")
            let sample = root.appending(path: "Practice")
            let studio = Studio(testDirectory: root.appending(path: "Engine"))
            func done() async {
                await studio.shutdown()
                try? fm.removeItem(at: root)
            }
            do {
                for dir in [root, sample, root.appending(path: "Engine")] {
                    try fm.createDirectory(
                        at: dir, withIntermediateDirectories: false,
                        attributes: [.posixPermissions: 0o700])
                }
                studio.preferences.onboarded = true
                studio.preferences.startMode = .background
                studio.preferences.localOnly = true
                studio.environment.foreground = {
                    XCTFail("File discovery must not inspect the foreground.")
                    throw UserIssue("Foreground access")
                }
                await studio.connect()
                guard studio.connection == .online else { throw UserIssue("No test engine.") }
                studio.newAgent()
                try await work(studio, sample)
            } catch {
                await done()
                throw error
            }
            await done()
        }

        private func wait(_ review: LocalInquiry) async throws {
            for _ in 0..<1500 where review.busy { try await Task.sleep(for: .milliseconds(30)) }
            XCTAssertFalse(review.busy)
            if let error = review.error { throw UserIssue(error) }
        }

        private func render(_ studio: Studio, page: String) async throws {
            _ = NSApplication.shared
            for dark in [false, true] {
                let root = CommandBar(studio).background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, dark ? .dark : .light)
                let view = NSHostingView(rootView: root)
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 646, height: 300),
                    styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = view
                try await Task.sleep(for: .milliseconds(60))
                let size = view.fittingSize
                XCTAssertEqual(size.width, 646, accuracy: 1)
                XCTAssertGreaterThan(size.height, 190)
                XCTAssertLessThan(size.height, 548)
                window.setContentSize(size)
                view.layoutSubtreeIfNeeded()
                let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                XCTAssertGreaterThan(png.count, 1000)
                if ProcessInfo.processInfo.environment["ORBIT_FIND_RENDERS"] == "1" {
                    let path = URL(filePath: #filePath).deletingLastPathComponent()
                        .deletingLastPathComponent()
                        .deletingLastPathComponent().appending(
                            path: ".build/finding-\(page)-\(dark ? "dark" : "light").png")
                    try png.write(to: path, options: .atomic)
                }
                window.contentView = nil
            }
        }

        #if ORBIT_ENGINE_TEST
            func testFindFilterAndRevalidateBeforeReadingOrOpening() async throws {
                try await fixture { studio, folder in
                    let name = "Studio proposal \(Int.random(in: 100...999)).md"
                    let file = folder.appending(path: name)
                    let sample =
                        "Arrival 09 April. Drop-point violet-739. Contact forest@example.invalid."
                    try sample.write(to: file, atomically: true, encoding: .utf8)
                    try "No match".write(
                        to: folder.appending(path: "Notes.txt"), atomically: true, encoding: .utf8)
                    studio.customPatterns = "violet-[0-9]+"
                    studio.draft = "Find the latest proposal in Downloads"
                    studio.submit()
                    let review = try XCTUnwrap(studio.inquiry)
                    XCTAssertNil(review.folder)
                    try await render(studio, page: "filters")
                    studio.searchFolder(folder, review: review)
                    try await wait(review)
                    let results = try XCTUnwrap(review.results)
                    XCTAssertEqual(results.matches.map(\.relative), [name])
                    let hit = try XCTUnwrap(results.matches.first)
                    XCTAssertTrue(hit.canPreview)
                    try await render(studio, page: "results")
                    studio.inspectMatch(hit, in: review, read: true)
                    try await wait(review)
                    let evidence = try XCTUnwrap(review.evidence)
                    XCTAssertTrue(evidence.excerpt.contains("09 April"))
                    XCTAssertFalse(evidence.excerpt.contains("violet-739"))
                    XCTAssertFalse(evidence.excerpt.contains("forest"))
                    XCTAssertTrue(evidence.labels.contains("PERSONAL"))
                    try await render(studio, page: "excerpt")
                    try await studio.validateEvidence(review)
                    try "Human edit".write(to: file, atomically: true, encoding: .utf8)
                    do {
                        try await studio.validateEvidence(review)
                        XCTFail("A stale result cannot leave this review.")
                    } catch {}
                    XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                    studio.endCommandEntry()
                    XCTAssertNil(studio.inquiry)
                    XCTAssertNil(review.evidence)
                }
            }

            func testFilteredFilesAreSelectedInOrderAndMustAllStillMatch() async throws {
                try await fixture { studio, folder in
                    let names = ["North", "East", "South", "West", "Reserve"].shuffled()
                    for (index, name) in names.enumerated() {
                        let text =
                            "Region,Slots\n\(name),\(index + 2)\n"
                            + (index == 1 ? "keep-private-token,forest@example.invalid" : "")
                        try text.write(
                            to: folder.appending(path: "\(name).csv"), atomically: true, encoding: .utf8)
                    }
                    studio.customPatterns = "keep-private-token"
                    studio.draft = "Find my CSV files"
                    studio.submit()
                    let review = try XCTUnwrap(studio.inquiry)
                    studio.searchFolder(folder, review: review)
                    try await wait(review)
                    let matches = try XCTUnwrap(review.results?.matches)
                    let files = try names.map { name in
                        try XCTUnwrap(matches.first { $0.relative == "\(name).csv" })
                    }
                    XCTAssertTrue(review.availableFiles.isEmpty)
                    studio.inspectMatch(files[0], in: review, read: true)
                    try await wait(review)
                    XCTAssertEqual(review.availableFiles.count, 4)
                    studio.includeFile(files[0], in: review)
                    XCTAssertTrue(review.extraFiles.isEmpty)
                    for file in files[1...3] {
                        studio.includeFile(file, in: review)
                        try await wait(review)
                        studio.includeFile(file, in: review)
                        XCTAssertFalse(review.busy)
                    }
                    XCTAssertTrue(review.availableFiles.isEmpty)
                    studio.includeFile(files[4], in: review)
                    XCTAssertEqual(review.extraFiles.map(\.match), Array(files[1...3]))
                    let selected = try XCTUnwrap(studio.selectedEvidence(review))
                    XCTAssertTrue(selected.labels.contains("PERSONAL"))
                    XCTAssertFalse(selected.excerpt.contains("forest"))
                    XCTAssertFalse(selected.excerpt.contains("keep-private-token"))
                    XCTAssertFalse(selected.excerpt.contains(".csv"))
                    XCTAssertFalse(selected.excerpt.contains(names[4]))
                    for (offset, name) in names.prefix(4).enumerated() {
                        XCTAssertTrue(
                            selected.excerpt.contains("[\(offset + 1)]\nRegion,Slots\n\(name)"))
                    }
                    try await studio.validateEvidence(review)
                    try await render(studio, page: "additional")
                    try "Revised by user".write(
                        to: folder.appending(path: files[2].relative), atomically: true, encoding: .utf8)
                    do {
                        try await studio.validateEvidence(review)
                        XCTFail("Do not send any source after even one approved input changed.")
                    } catch {}
                    studio.endCommandEntry()
                    XCTAssertNil(studio.inquiry)
                    XCTAssertTrue(review.extraFiles.isEmpty)
                    XCTAssertNil(review.folder)
                }
            }

            func testOversizedSelectionRequiresExplicitRemovalInsteadOfSilentClipping() async throws {
                try await fixture { studio, folder in
                    for region in ["Spring", "Autumn", "Summer", "Winter"] {
                        let text = String(repeating: "Plan,Window\n\(region),Morning\n", count: 300)
                        try text.write(
                            to: folder.appending(path: "\(region).csv"), atomically: true,
                            encoding: .utf8)
                    }
                    studio.draft = "Find my CSV files"
                    studio.submit()
                    let review = try XCTUnwrap(studio.inquiry)
                    studio.searchFolder(folder, review: review)
                    try await wait(review)
                    let matches = try XCTUnwrap(review.results?.matches)
                    studio.inspectMatch(try XCTUnwrap(matches.first), in: review, read: true)
                    try await wait(review)
                    for file in matches.dropFirst() {
                        studio.includeFile(file, in: review)
                        try await wait(review)
                    }
                    XCTAssertThrowsError(try studio.selectedEvidence(review))
                    review.extraFiles.removeAll()
                    let single = try XCTUnwrap(studio.selectedEvidence(review))
                    XCTAssertTrue(single.truncated)
                    XCTAssertEqual(single.excerpt, review.evidence?.excerpt)
                    XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                }
            }

            func testCancellingReviewWhileLoadingDoesNotPresentALateResult() async throws {
                try await fixture { studio, folder in
                    studio.draft = "Find my CSV files"
                    studio.submit()
                    let review = try XCTUnwrap(studio.inquiry)
                    studio.searchFolder(folder, review: review)
                    let pending = review.work
                    studio.emergencyStop()
                    await pending?.value
                    XCTAssertNil(review.folder)
                    XCTAssertNil(review.results)
                    XCTAssertNil(studio.inquiry)
                }
            }

            func testProtectEvenAnEditableOutputBeforeHandoff() async throws {
                try await fixture { studio, _ in
                    let safe = try await studio.protectText("Reply to user@example.invalid next week")
                    XCTAssertFalse(safe.text.contains("user@"))
                    XCTAssertTrue(safe.labels.contains("PERSONAL"))
                    studio.preferences.localOnly = false
                    let review = try XCTUnwrap(studio.startInquiry("Draft a short note"))
                    review.body = "Meet by the north gate at noon"
                    review.phase = .draft
                    studio.reviewMail(review)
                    try await wait(review)
                    XCTAssertEqual(review.phase, .permission)
                    XCTAssertEqual(review.body, review.reviewedBody)
                    try await render(studio, page: "permission")
                    review.phase = .draft
                    review.reviewedBody = nil
                    review.body = "Use this token: fake key"
                    studio.reviewMail(review)
                    await review.work?.value
                    XCTAssertNotNil(review.error)
                    XCTAssertNil(review.reviewedBody)
                    XCTAssertEqual(review.phase, .draft)
                }
            }
        #endif

        #if ORBIT_APPLE_MODEL_TEST
            func testApplePlannerFindsIndependentToolsWithoutForegroundAccess() async throws {
                if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
                try await fixture { studio, _ in
                    studio.preferences.provider = .apple
                    studio.draft =
                        "Check my email inbox, then visit https://museum.example.org and read its opening hours."
                    studio.suggestOutline()
                    let review = try XCTUnwrap(studio.inquiry)
                    try await wait(review)
                    try await render(studio, page: "proposal")
                    let plan = try XCTUnwrap(review.proposal)
                    XCTAssertEqual(plan.command?.steps.map(\.title), ["Mail", "museum.example.org"])
                    XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                    XCTAssertNil(studio.pendingRemote)
                }
            }

            func testAppleAnswersFromReviewedTextWithoutAnotherApplication() async throws {
                if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
                try await fixture { studio, folder in
                    let room = ["Ocean", "Rose", "Cherry"].randomElement()!
                    try "Please meet in the \(room) Room on Friday afternoon."
                        .write(
                            to: folder.appending(path: "Rehearsal.md"), atomically: true, encoding: .utf8
                        )
                    studio.preferences.provider = .apple
                    studio.draft =
                        "Find the rehearsal file in Downloads and tell me which room to meet in."
                    studio.submit()
                    let review = try XCTUnwrap(studio.inquiry)
                    XCTAssertTrue(review.answering)
                    studio.searchFolder(folder, review: review)
                    try await wait(review)
                    studio.inspectMatch(
                        try XCTUnwrap(review.results?.matches.first), in: review, read: true)
                    try await wait(review)
                    studio.prepareResponse(review)
                    try await wait(review)
                    XCTAssertEqual(review.phase, .answer)
                    XCTAssertEqual(review.answerProvider, .apple)
                    XCTAssertTrue(review.body.localizedCaseInsensitiveContains(room))
                    try await render(studio, page: "answer")
                    XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                    XCTAssertNil(review.reviewedBody)
                }
            }

            func testAppleLocalWriterFromSelectedFileNoMailAccount() async throws {
                if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
                try await fixture { studio, folder in
                    let day = ["Tuesday", "Monday", "Friday"].randomElement()!
                    let text = "The rehearsal will be on \(day) in the West Hall."
                    try text.write(
                        to: folder.appending(path: "Rehearsal.txt"), atomically: true, encoding: .utf8)
                    studio.preferences.provider = .apple
                    studio.draft =
                        "Find my rehearsal file in Downloads and draft an email confirming the day and location."
                    studio.submit()
                    let review = try XCTUnwrap(studio.inquiry)
                    XCTAssertTrue(review.proposal?.compose == true)
                    studio.searchFolder(folder, review: review)
                    try await wait(review)
                    let match = try XCTUnwrap(review.results?.matches.first)
                    studio.inspectMatch(match, in: review, read: true)
                    try await wait(review)
                    studio.prepareResponse(review)
                    try await wait(review)
                    XCTAssertEqual(review.phase, .draft)
                    XCTAssertTrue(review.body.contains(day))
                    XCTAssertTrue(review.body.contains("West Hall"))
                    XCTAssertNotNil(studio.mailBlock)
                    try await render(studio, page: "draft")
                    XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                }
            }
        #endif
    }
#endif
