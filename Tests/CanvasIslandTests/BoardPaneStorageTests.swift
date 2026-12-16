import Foundation
import Testing

@testable import Base
@testable import Work

// The one piece of the canvas-first board pane that is not view recomposition:
// which UserDefaults key each remembered flag lives under.
//
// It is worth a test because the keys are a CONTRACT BETWEEN VIEWS, not a
// private detail. The current view keys and the retired keys that deletion
// still cleans up all live here; a one-character drift would otherwise leave
// state behind under a board id nothing can name again.

@Suite("Board pane storage keys")
struct BoardPaneStorageTests {
    private let boardID = UUID(uuidString: "1B0A3D2C-4E5F-6789-ABCD-EF0123456789")!

    @Test("the transcript-shown key is per board")
    func transcriptShownIsPerBoard() {
        let other = UUID()
        #expect(BoardPaneStorage.transcriptShownKey(boardID: boardID)
                == "transcript-shown-\(boardID.uuidString)")
        #expect(BoardPaneStorage.transcriptShownKey(boardID: boardID)
                != BoardPaneStorage.transcriptShownKey(boardID: other))
    }

    // The retired keys are spelled out as literals on purpose. Deriving the
    // expectation from the same helper under test would assert only that the
    // function equals itself; what actually has to hold is that these strings
    // match the values older builds wrote and deletion still removes.
    @Test("the retired canvas-expanded key remains stable for cleanup")
    func canvasExpandedRemainsStable() {
        #expect(BoardPaneStorage.canvasExpandedKey(boardID: boardID)
                == "canvas-expanded-1B0A3D2C-4E5F-6789-ABCD-EF0123456789")
    }

    @Test("the navigator collapse key is per board")
    func navigatorCollapsedIsPerBoard() {
        let other = UUID()
        #expect(BoardPaneStorage.navigatorCollapsedKey(boardID: boardID)
                == "navigator-collapsed-1B0A3D2C-4E5F-6789-ABCD-EF0123456789")
        #expect(BoardPaneStorage.navigatorCollapsedKey(boardID: boardID)
                != BoardPaneStorage.navigatorCollapsedKey(boardID: other))
    }

    @Test("the retired transcript-expanded key remains stable for cleanup")
    func transcriptExpandedRemainsStable() {
        #expect(BoardPaneStorage.transcriptExpandedKey(.board(id: boardID, sessionID: "abc"))
                == "transcript-expanded-1B0A3D2C-4E5F-6789-ABCD-EF0123456789")
        #expect(BoardPaneStorage.transcriptExpandedKey(.session(id: "abc"))
                == "transcript-expanded-abc")
    }

    /// The retired cleanup key was board-scoped, so it must still ignore the
    /// session id when removing values written by older builds.
    @Test("the retired board cleanup key ignores the session id")
    func retiredBoardKeyIgnoresSession() {
        #expect(BoardPaneStorage.transcriptExpandedKey(.board(id: boardID, sessionID: "one"))
                == BoardPaneStorage.transcriptExpandedKey(.board(id: boardID, sessionID: "two")))
    }

    /// VOI-104: a deleted board must not leave four remembered flags behind
    /// in `UserDefaults` under a uuid nothing can ever name again. The keys
    /// are built here, so the forgetting is built here too.
    @Test("purging a board removes every remembered flag it had, and nobody else's")
    func purgeRemovesEveryKey() {
        let suite = "board-pane-purge-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let other = UUID()
        defaults.set(true, forKey: BoardPaneStorage.transcriptShownKey(boardID: boardID))
        defaults.set(true, forKey: BoardPaneStorage.canvasExpandedKey(boardID: boardID))
        defaults.set(true, forKey: BoardPaneStorage.navigatorCollapsedKey(boardID: boardID))
        defaults.set(true, forKey: BoardPaneStorage.transcriptExpandedKey(.board(id: boardID, sessionID: "s")))
        defaults.set(true, forKey: BoardPaneStorage.transcriptShownKey(boardID: other))

        let removed = BoardPaneStorage.purge(boardID: boardID, from: defaults)

        #expect(removed == 4)
        #expect(defaults.object(forKey: BoardPaneStorage.transcriptShownKey(boardID: boardID)) == nil)
        #expect(defaults.object(forKey: BoardPaneStorage.canvasExpandedKey(boardID: boardID)) == nil)
        #expect(defaults.object(forKey: BoardPaneStorage.navigatorCollapsedKey(boardID: boardID)) == nil)
        #expect(defaults.object(forKey:
            BoardPaneStorage.transcriptExpandedKey(.board(id: boardID, sessionID: "s"))) == nil)
        #expect(defaults.object(forKey: BoardPaneStorage.transcriptShownKey(boardID: other)) != nil,
                "another board's pane state is not this board's to forget")
    }
}
