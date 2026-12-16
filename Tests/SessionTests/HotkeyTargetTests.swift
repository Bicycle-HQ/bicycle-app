import Foundation
import Testing
@testable import Base
@testable import Perceive
@testable import Work

/// VOI-37's targeting rule, in the one place it is allowed to live.
///
/// The owner re-scoped the ticket to settle this: *"if I have selected session
/// 1, then inside session 1 the hotkey should work the way it is."* The key
/// acts on the **selected board** — not on the frontmost window, not on the
/// last board you talked to, not on whatever session discovery happens to be
/// listing. Dispatching into the wrong repository is this product's worst
/// failure mode, and a global key pressed from inside a terminal is the least
/// visible place for it to happen.
///
/// So resolution is a pure function of two inputs and returns either a target
/// or a **sentence to show the person**. There is no third case: the key never
/// silently does nothing.
@Suite("The global key acts on the selected board")
struct HotkeyTargetTests {

    private func board(_ name: String = "canvas-mac") -> Board {
        Board.headless(name: name, cwd: "/tmp/\(name)", agent: .claude)
    }

    private func session(for board: Board) -> AgentSession {
        AgentSession(pid: 4242, backgroundID: nil, cwd: board.cwd, kind: "headless",
                     startedAt: nil, sessionID: board.sessionID, name: board.name, activity: nil)
    }

    @Test("a selected board with a live session is the target")
    func selectedBoardWithSessionResolves() {
        let board = board()
        let session = session(for: board)
        #expect(HotkeyTarget.resolve(selectedBoard: board, session: session)
                == .board(board, session))
    }

    @Test("nothing selected is refused, with a line the person can act on")
    func nothingSelectedIsRefused() {
        guard case let .none(reason) = HotkeyTarget<AgentSession>.resolve(selectedBoard: nil, session: nil) else {
            Issue.record("a key press with nothing selected must not resolve to a board")
            return
        }
        #expect(reason.localizedCaseInsensitiveContains("board"),
                "the hint has to name what is missing, or it is just a beep: \(reason)")
    }

    @Test("a board whose session has exited is refused, and the reason names the board")
    func boardWithoutASessionIsRefused() {
        // Real and common: an attached board outlives the terminal it was
        // attached to. `SessionManager.session(for:)` deliberately returns
        // nil rather than a stand-in, because the socket is genuinely gone.
        let board = board("orphaned")
        guard case let .none(reason) = HotkeyTarget<AgentSession>.resolve(selectedBoard: board, session: nil) else {
            Issue.record("a board with no session behind it has nowhere to send a brief")
            return
        }
        #expect(reason.contains("orphaned"),
                "with no window in front of them, the board's NAME is the only way the person knows which one is stuck: \(reason)")
    }

    @Test("a session with no board is refused — the board is what carries the target")
    func sessionWithoutABoardIsRefused() {
        // Boards fixed this ticket's original blocker (VOI-29): the target is
        // a thing the person created and named, not a `dirname-XX` row that
        // discovery may or may not still be reporting. A bare session,
        // therefore, is not a target.
        let session = session(for: board())
        guard case .none = HotkeyTarget.resolve(selectedBoard: nil, session: session) else {
            Issue.record("resolution must go through the board, or the key acquires a second targeting rule")
            return
        }
    }

    @Test("the refusal reads as one line, not a paragraph")
    func reasonsAreOneLine() {
        // It is rendered in a floating HUD next to the pointer while the
        // person is looking at another app. Anything that wraps is not read.
        let reasons = [
            HotkeyTarget<AgentSession>.resolve(selectedBoard: nil, session: nil),
            HotkeyTarget<AgentSession>.resolve(selectedBoard: board(), session: nil),
        ].compactMap { target -> String? in
            guard case let .none(reason) = target else { return nil }
            return reason
        }
        #expect(reasons.count == 2)
        for reason in reasons {
            #expect(!reason.contains("\n"), "multi-line hint: \(reason)")
            #expect(reason.count <= 90, "too long to read in a HUD (\(reason.count) chars): \(reason)")
        }
    }
}
