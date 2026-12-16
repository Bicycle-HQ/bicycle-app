import Foundation
import Testing
@testable import Runtime

/// The version number and the milestone ladder it tracks.
///
/// Canvas is built to the skateboard model, and the version says where on
/// that ladder a build sits: the minor version IS the milestone number, so
/// 0.3.x is M3 and there is no separate place for the two to disagree.
struct CanvasVersionTests {

    @Test("the ladder runs skateboard to car with no gaps, ending at the destination")
    func ladderIsCompleteAndOrdered() {
        let numbered = CanvasMilestone.ladder.filter { $0.number != nil }
        #expect(numbered.map(\.number) == [1, 2, 3, 4, 5, 6], "M1 through M6, no gaps")
        #expect(CanvasMilestone.ladder.last == .ferrari, "the ladder ends where it is going")
        #expect(CanvasMilestone.ferrari.number == nil, "the destination is not a numbered milestone")
    }

    /// The names are the ones on the tickets, not invented ones. A ladder
    /// that disagrees with Linear is worse than no ladder.
    @Test("each milestone carries the name its ticket uses")
    func namesMatchTheTickets() {
        #expect(CanvasMilestone.skateboard.name == "Skateboard")
        #expect(CanvasMilestone.scooter.name == "Scooter")
        #expect(CanvasMilestone.bike.name == "Bike")
        #expect(CanvasMilestone.motorcycle.name == "Motorcycle")
        #expect(CanvasMilestone.car.name == "Car")
        #expect(CanvasMilestone.ferrari.name == "Ferrari")
        // M2 shipped without a vehicle name on its ticket, and inventing one
        // here would be the ladder drifting from the tickets on day one.
        #expect(CanvasMilestone.readback.name == "Read-back")
    }

    // MARK: - Version to milestone

    @Test("the minor version selects the milestone")
    func minorVersionSelectsTheMilestone() {
        #expect(CanvasVersion.milestone(for: "0.1.0") == .skateboard)
        #expect(CanvasVersion.milestone(for: "0.2.4") == .readback)
        #expect(CanvasVersion.milestone(for: "0.3.1") == .scooter)
        #expect(CanvasVersion.milestone(for: "0.6.0") == .car)
    }

    /// 1.0 is the destination, not milestone one. Reading the MAJOR version
    /// as a milestone number would make the first release look like a
    /// regression to the skateboard.
    @Test("1.0 is the destination rather than milestone one")
    func oneDotZeroIsTheDestination() {
        #expect(CanvasVersion.milestone(for: "1.0.0") == .ferrari)
        #expect(CanvasVersion.milestone(for: "2.1.0") == .ferrari)
    }

    @Test("a version past the ladder resolves to the destination rather than nothing")
    func versionsPastTheLadderDoNotVanish() {
        #expect(CanvasVersion.milestone(for: "0.9.0") == .ferrari,
                "better to over-claim the destination than to render no milestone at all")
    }

    /// The version string comes from the bundle, so a malformed one is
    /// possible in principle and must not crash a window that only wants to
    /// draw a label.
    @Test("an unparseable version resolves to nil rather than trapping")
    func malformedVersionsAreSurvivable() {
        #expect(CanvasVersion.milestone(for: "") == nil)
        #expect(CanvasVersion.milestone(for: "not-a-version") == nil)
        #expect(CanvasVersion.milestone(for: "0") == nil, "a bare major has no milestone to name")
    }

    // MARK: - How it reads

    @Test("the summary names both the number and where it sits on the ladder")
    func summaryIsReadable() {
        #expect(CanvasVersion.summary(for: "0.3.1") == "0.3.1 · M3 Scooter")
        #expect(CanvasVersion.summary(for: "1.0.0") == "1.0.0 · Ferrari",
                "the destination has no M-number to show")
        #expect(CanvasVersion.summary(for: "garbage") == "garbage",
                "an unreadable version still shows itself rather than disappearing")
    }
}
