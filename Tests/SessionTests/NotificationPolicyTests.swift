import Foundation
import Testing
import Work

@Suite("NotificationPolicy")
struct NotificationPolicyTests {
    private typealias P = NotificationPolicy
    private let silent = P.Delivery(.sidePanel)

    private func decide(_ policy: P, _ event: P.Event, _ place: P.Place, call: Bool, board: UUID? = nil) -> P.Delivery {
        policy.decide(event: event, presence: .init(place, inCall: call), board: board)
    }

    @Test func defaults() {
        let p = P()
        #expect(decide(p, .needsYou, .onBoard, call: true) == .init(.speak))
        #expect(decide(p, .needsYou, .away, call: true) == .init(.banner))
        #expect(decide(p, .result, .onBoard, call: true) == .init(.speak))
        #expect(decide(p, .result, .away, call: true) == silent)
        #expect(decide(p, .failed, .onBoard, call: true) == silent)
        #expect(decide(p, .failed, .away, call: false) == silent)
    }

    @Test func noCallNeverSpeaks() {
        var p = P()
        p.set(.speak, for: .result, at: .away)
        #expect(decide(p, .result, .away, call: false) == .init(.banner))
        #expect(decide(p, .needsYou, .onBoard, call: false) == silent)
    }

    @Test func progressSpeaksOnlyInACallOnItsBoard() {
        #expect(decide(P(), .progress, .onBoard, call: true) == .init(.speak))
        #expect(decide(P(), .progress, .away, call: true) == silent)
        #expect(decide(P(), .progress, .onBoard, call: false) == silent)
    }

    @Test func mutedAndQuietHoursLeaveOnlyAQuestionBanner() {
        let board = UUID()
        var muted = P()
        muted.mutedBoards = [board]
        #expect(decide(muted, .needsYou, .onBoard, call: true, board: board) == .init(.banner))
        #expect(decide(muted, .result, .onBoard, call: true, board: board) == silent)
        var quiet = P()
        quiet.set(.banner, for: .result, at: .away)
        quiet.quietHours = .init(enabled: true, start: 0, end: 24 * 60)
        #expect(decide(quiet, .result, .away, call: false) == silent)
        #expect(decide(quiet, .needsYou, .away, call: false) == .init(.banner))
    }

    @Test func anOldSavedPolicyKeepsMutesAndStyleAndTakesNewDefaults() throws {
        let board = UUID()
        let old = """
        {"channels":["result",["noCall","bannerAndTone"]],"style":"oneLine","sayBoardName":true,
         "mutedBoards":["\(board.uuidString)"],"quietHours":{"enabled":true,"start":60,"end":120}}
        """
        let p = try JSONDecoder().decode(P.self, from: Data(old.utf8))
        #expect(p.choices.isEmpty)
        #expect(p.style == .oneLine)
        #expect(p.mutedBoards == [board])
        #expect(p.quietHours == .init(enabled: true, start: 60, end: 120))
    }
}
