#if DEBUG && ORBIT_ENGINE_TEST && ORBIT_OFFICE_TRIAL
    import XCTest
    @testable import InteractionSupport

    @MainActor final class FileComparisonTests: XCTestCase {
        func testThreePublicSourcesExcludeFourthFileAndRejectEditedExtra() async throws {
            try await verify(maskContacts: false)
        }

        func testSelectedPersonalMarkersAreAbsentFromTheWire() async throws {
            try await verify(maskContacts: true)
        }

        private func verify(maskContacts: Bool) async throws {
            let result = try await FileComparisonTrial.rehearse(maskContacts: maskContacts)
            XCTAssertTrue(result.staleRejected)
            XCTAssertTrue(result.passed)
            XCTAssertEqual(result.calls, 1)
            XCTAssertEqual(result.tokens, 520)
            XCTAssertEqual(result.costUSD, 0.00011, accuracy: 0.0000001)
        }

        func testInventoryGraderNeedsBothMatchingFieldsAndNoDecoys() {
            for masked in [false, true] {
                for _ in 0..<16 {
                    let sample = DispatchSample(withEmail: masked)
                    let answer = "\(sample.code) \(sample.units)"
                    XCTAssertTrue(sample.grade(answer))
                    XCTAssertTrue(sample.grade("\(sample.code): \(sample.units)."))
                    for wrong in [
                        sample.code, String(sample.units), "\(sample.code) -\(sample.units)",
                        "\(sample.code) \(sample.units + 1)", "MISSING \(sample.units)",
                        answer + " or ALTERNATE",
                        sample.filteredEvidence, "Not \(answer)",
                    ] {
                        XCTAssertFalse(sample.grade(wrong))
                    }
                    XCTAssertFalse(sample.filteredEvidence.contains(sample.marker))
                    XCTAssertEqual(sample.filteredEvidence.contains("[redacted]"), masked)
                    XCTAssertEqual(sample.initial.prefix(2), sample.tables.prefix(2))
                    XCTAssertNotEqual(sample.initial.last, sample.tables.last)
                }
            }
        }
    }
#endif
