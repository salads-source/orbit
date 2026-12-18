import ApplicationServices
import OrbitCore
import XCTest

@testable import OrbitAccessibility

final class NativeLinkTests: XCTestCase {
    func testBoundedSliceRejectsOversizedAndUnusableResults() {
        for (status, response, expected): (AXError, [Int]?, [Int]) in [
            (.success, [1, 2], [1, 2]), (.success, [], []), (.success, nil, []),
            (.success, [1, 2, 3], []), (.cannotComplete, [1], []), (.noValue, nil, []),
            (.apiDisabled, nil, []), (.invalidUIElement, nil, []),
        ] {
            let actual = NativeLinks.read(
                limit: 2,
                slice: {
                    XCTAssertEqual($0, 3)
                    return (status, response)
                },
                count: {
                    XCTFail("Unexpected count"); return (.failure, 0)
                },
                all: {
                    XCTFail("Unexpected fallback"); return (.failure, nil)
                })
            XCTAssertEqual(actual, expected)
        }
        for limit in [-1, 0, 9, Int.max] {
            let result: [Int] = NativeLinks.read(
                limit: limit,
                slice: { _ in
                    XCTFail(); return (.failure, nil)
                },
                count: {
                    XCTFail(); return (.failure, 0)
                },
                all: {
                    XCTFail(); return (.failure, nil)
                })
            XCTAssertTrue(result.isEmpty)
        }
    }

    func testWholeAttributeRequiresASmallMatchingCount() {
        for status in [AXError.illegalArgument, .attributeUnsupported, .notImplemented] {
            for (countStatus, size) in [(AXError.success, 0), (.success, 3), (.cannotComplete, 1)] {
                let result: [Int] = NativeLinks.read(
                    limit: 2, slice: { _ in (status, nil) }, count: { (countStatus, size) },
                    all: {
                        XCTFail(); return (.success, [1])
                    })
                XCTAssertTrue(result.isEmpty)
            }
            for (fullStatus, values, expected): (AXError, [Int]?, [Int]) in [
                (.success, [1, 2], [1, 2]), (.success, [1], []),
                (.success, [1, 2, 3], []), (.success, nil, []), (.cannotComplete, [1, 2], []),
            ] {
                let result = NativeLinks.read(
                    limit: 2, slice: { _ in (status, nil) }, count: { (.success, 2) },
                    all: { (fullStatus, values) })
                XCTAssertEqual(result, expected)
            }
        }
    }

    func testExtendedWaitIsOnlyForLinkedClicksAndHasATimeBudget() {
        let start = ContinuousClock.now
        let slow = NativeEffect.Polling(.click, linked: true, start: start)
        XCTAssertEqual(slow.delays.reduce(Duration.zero, +), .milliseconds(1520))
        XCTAssertTrue(slow.canRead(at: start.advanced(by: .milliseconds(1520))))
        XCTAssertFalse(slow.canRead(at: start.advanced(by: .milliseconds(2250))))
        XCTAssertFalse(slow.canRead(at: start.advanced(by: .seconds(3))))
        for (verb, linked) in [(Action.Verb.click, false), (.press, true), (.type, true)] {
            let normal = NativeEffect.Polling(verb, linked: linked, start: start)
            XCTAssertEqual(normal.delays.reduce(Duration.zero, +), .milliseconds(340))
        }
    }

    func testFingerprintDistinguishesMissingAndExplicitStates() {
        var states: Set<String> = []
        let values: [Bool?] = [nil, false, true]
        for selected in values {
            for enabled in values {
                for expanded in values {
                    for focused in [false, true] {
                        let state = NativeIdentity.controlState(
                            enabled: enabled, selected: selected, expanded: expanded, focused: focused)
                        XCTAssertTrue(states.insert(state).inserted)
                    }
                }
            }
        }
        XCTAssertEqual(states.count, 54)
    }
}
