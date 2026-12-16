import Foundation
import Testing
@testable import Compose

// — the island's `change` body was silently dropped by `JSONSerialization.isValidJSONObject` on every message
// that carried elements, because Excalidraw elements routinely carry a non-finite NSNumber (NaN/Infinity) or
// another non-JSON leaf.

struct JSONBodySanitizerTests {
    @Test
    func sanitizesNestedNonFiniteNumberAndDatePreservingBoolAndNull() {
        let body: [String: Any] = [
            "type": "change",
            "elements": [
                [
                    "id": "a",
                    "x": Double.nan,
                    "updated": Date(),
                    "locked": false,
                    "boundElements": NSNull(),
                ] as [String: Any],
            ],
        ]

        let (sanitised, reports) = JSONBodySanitizer.sanitize(body)

        #expect(JSONSerialization.isValidJSONObject(sanitised))

        let dict = sanitised as? [String: Any]
        let elements = dict?["elements"] as? [Any]
        let element = elements?.first as? [String: Any]

        let locked = element?["locked"]
        #expect((locked as? Bool) == false)
        #expect(element?["boundElements"] is NSNull)

        // Dictionary keys are visited in sorted order (Swift's native `Dictionary` has no iteration-order
        // guarantee), so among this element's keys "updated" sorts before "x".
        #expect(reports.map(\.path) == ["elements[0].updated", "elements[0].x"])
        #expect(reports.map(\.reason) == ["date", "non-finite number"])
    }

    @Test
    func cleanBodyReturnsEqualObjectAndNoReports() {
        let body: [String: Any] = [
            "type": "change",
            "elements": [
                ["id": "a", "x": 1.5, "y": 2.0] as [String: Any],
            ],
            "appStateVersion": 3,
        ]

        let (sanitised, reports) = JSONBodySanitizer.sanitize(body)

        #expect(reports.isEmpty)
        #expect(NSDictionary(dictionary: sanitised as! [String: Any])
            .isEqual(to: body))
    }

    @Test
    func infiniteNumberInArrayIsReportedByIndex() {
        let body: [String: Any] = [
            "points": [1.0, Double.infinity, 3.0],
        ]

        let (sanitised, reports) = JSONBodySanitizer.sanitize(body)

        #expect(JSONSerialization.isValidJSONObject(sanitised))
        #expect(reports.map(\.path) == ["points[1]"])
        #expect(reports.map(\.reason) == ["non-finite number"])
    }
}
