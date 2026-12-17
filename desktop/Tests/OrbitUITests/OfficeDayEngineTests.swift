#if DEBUG && ORBIT_ENGINE_TEST && ORBIT_OFFICE_TRIAL
    import Foundation
    import InteractionSupport
    import OrbitCore
    import XCTest
    @testable import OrbitUI

    @MainActor final class OfficeDayEngineTests: XCTestCase {
        func testExplicitSitesBeforeFilesStayInUnprivilegedReview() throws {
            for provider in ProviderKind.allCases {
                let studio = Studio(
                    testDirectory: FileManager.default.temporaryDirectory.appending(
                        path: UUID().uuidString))
                studio.preferences.onboarded = true
                studio.preferences.provider = provider
                studio.preferences.startMode = .background
                studio.preferences.localOnly = true
                studio.connection = .online
                studio.newAgent()
                studio.environment.foreground = {
                    XCTFail("Unexpected foreground inspection")
                    throw CancellationError()
                }
                studio.draft =
                    "Read the plan at planning.test/areas, my shifts file and the map at https://routes.test/north, then draft a message to the team."
                studio.submit()
                let review = try XCTUnwrap(studio.inquiry, provider.rawValue)
                XCTAssertEqual(review.phase, .outline)
                XCTAssertEqual(review.proposal?.compose, true)
                XCTAssertEqual(review.proposal?.search?.words, "shifts")
                XCTAssertEqual(
                    review.proposal?.beforeSearch?.steps.first?.destination,
                    .website(url: "https://planning.test/areas", instruction: "Read the visible text"))
                XCTAssertEqual(
                    review.proposal?.command?.steps.first?.destination,
                    .website(url: "https://routes.test/north", instruction: "Read the visible text"))
                XCTAssertFalse(review.busy)
                XCTAssertEqual(review.spentCalls, 0)
                XCTAssertNil(review.pending)
                XCTAssertNil(review.folder)
                XCTAssertNil(studio.pendingRemote)
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
                studio.preferences.sites = ["https://different.test"]
                XCTAssertNil(studio.inquiry)
            }
        }

        func testDryRunOrAmbiguousDraftCannotOpenSourcesOrSilentlyDiscardWork() {
            let studio = Studio(
                testDirectory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
            studio.preferences.onboarded = true
            studio.preferences.provider = .mock
            studio.connection = .online
            studio.newAgent()
            studio.mode = .dryRun
            let request = "Read my shifts file and planning.test, then draft a message"
            studio.draft = request
            studio.submit()
            XCTAssertNotNil(studio.routePreview)
            XCTAssertNil(studio.inquiry)
            studio.mode = .background
            for text in [
                request + " and send it", request + " in another app",
                "Read my shifts file and planning.test/?user=private, then draft a message",
            ] {
                studio.draft = text
                studio.submit()
                XCTAssertNil(studio.inquiry, text)
                XCTAssertNil(studio.pendingRemote)
                XCTAssertTrue(studio.snapshot.tasks.isEmpty)
            }
        }

        func testOfflineResponsesRehearsal() async throws {
            let result = try await OfficeTrial.rehearse()
            XCTAssertTrue(result.passed)
            XCTAssertTrue(result.staleRejected)
            XCTAssertEqual(result.calls, 1)
            XCTAssertEqual(result.tokens, 520 * result.calls)
            XCTAssertEqual(result.costUSD, 0.00011 * Double(result.calls), accuracy: 0.0000001)
        }

        #if ORBIT_APPLE_MODEL_TEST
            func testLiveWorkshopReminderWithApple() async throws {
                if let reason = OnDeviceModel.unavailable { throw XCTSkip(reason) }
                let result = try await OfficeTrial.run(
                    live: false,
                    provider: { _ in
                        XCTFail("Unexpected remote provider"); throw CancellationError()
                    },
                    validate: { _ in XCTFail("Unexpected external request") })
                XCTAssertTrue(result.staleRejected)
                XCTAssertTrue(
                    result.passed,
                    "The reminder omitted a required fact or mixed up workshop assignments.")
                XCTAssertEqual(result.calls, 1)
                XCTAssertGreaterThan(result.tokens, 0)
                XCTAssertEqual(result.costUSD, 0)
                print(
                    "OfficeDay Apple pass=\(result.passed), staleRejected=\(result.staleRejected), calls=\(result.calls), tokens=\(result.tokens), seconds=\(result.seconds)"
                )
            }
        #endif

        func testSyntheticGradeRequiresCorrectNewAssignmentAndNoDecoys() {
            for _ in 0..<8 {
                var day = OfficeDay()
                let first = day.expected
                XCTAssertTrue(day.grade(first.joined(separator: " ")))
                XCTAssertFalse(day.grade(day.roster + day.notice))
                day.changeAssignment()
                XCTAssertEqual(day.expected[0], first[0])
                XCTAssertNotEqual(day.expected[1], first[1])
                XCTAssertFalse(day.grade(first.joined(separator: " ")))
                XCTAssertFalse(day.grade(day.expected.dropLast().joined(separator: " ")))
                XCTAssertFalse(day.grade((day.expected + ["Birch"]).joined(separator: " ")))
                XCTAssertTrue(day.grade(day.expected.joined(separator: " ")))
            }
        }
    }
#endif
