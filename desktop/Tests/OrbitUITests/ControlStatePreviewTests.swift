import Foundation
import OrbitCore
import XCTest

@testable import OrbitUI

final class ControlStatePreviewTests: XCTestCase {
    func testInspectionShowsOnlyReportedBooleanControlState() throws {
        let json = """
            {"id":"test","goal":"Show controls","mode":"background","target":"native:test",
            "state":"OBSERVING","provider":"mock","summary":"","created_at":1,"updated_at":1,
            "priority":1,"history":[],"metrics":{},"preview":{"width":240,"height":150,
            "source":"accessibility","elements":[
                {"id":"row","role":"AXRow","text":"Detail","enabled":false,"selected":true,
                    "expanded":false,"focused":true},
                {"id":"other","role":"AXButton","text":"Next","enabled":"false"}]}}
            """
        let task = try Wire.decode(Agent.self, Data(json.utf8))
        let view = try XCTUnwrap(RenderedPreview(task))
        XCTAssertEqual(
            view.elements.map(\.stateDescription),
            ["Disabled · Selected · Collapsed · Focused", ""])
    }
}
