import Foundation
import Testing
@testable import Base
@testable import Work

// The sidebar groups boards under their folder, many boards to a folder, most recently active first.

@Suite("BoardFolders")
struct BoardFoldersTests {

    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func board(_ name: String, cwd: String, created: TimeInterval, updated: TimeInterval? = nil) -> Board {
        var board = Board(name: name, cwd: cwd, target: .headless(agent: .claude, sessionID: UUID()),
                          createdAt: base.addingTimeInterval(created))
        board.updatedAt = updated.map { base.addingTimeInterval($0) }
        return board
    }

    @Test("boards on the same folder share one group, trailing slash or not")
    func sameFolderOneGroup() {
        let a = board("a", cwd: "/tmp/repo", created: 0)
        let b = board("b", cwd: "/tmp/repo/", created: 10)
        let folders = BoardFolders.group([a, b])
        #expect(folders.count == 1)
        #expect(folders.first?.name == "repo")
        #expect(folders.first?.boards.map(\.name) == ["b", "a"])
    }

    @Test("boards and folders are ordered by last activity, newest first")
    func orderedByLastActivity() {
        let old = board("old", cwd: "/w/one", created: 0, updated: 500)
        let fresh = board("fresh", cwd: "/w/one", created: 100)
        let other = board("other", cwd: "/w/two", created: 300)
        let folders = BoardFolders.group([fresh, other, old])
        #expect(folders.map(\.name) == ["one", "two"], "one's newest activity (500) beats two's (300)")
        #expect(folders.first?.boards.map(\.name) == ["old", "fresh"], "updatedAt outranks a later createdAt")
    }

    @Test("two folders with the same name stay apart")
    func sameNameDifferentPaths() {
        let a = board("a", cwd: "/x/app", created: 0)
        let b = board("b", cwd: "/y/app", created: 10)
        let folders = BoardFolders.group([a, b])
        #expect(folders.count == 2)
        #expect(Set(folders.map(\.path)) == ["/x/app", "/y/app"])
    }

    @Test("a board with no folder gets a group of its own")
    func emptyFolder() {
        let folders = BoardFolders.group([board("loose", cwd: "", created: 0)])
        #expect(folders.count == 1)
        #expect(folders.first?.name == "No folder")
        #expect(folders.first?.boards.map(\.name) == ["loose"])
    }

    @Test("compact ages read like a sidebar: now, minutes, hours, days, then a date")
    func compactAge() {
        let now = base
        #expect(BoardFolders.compactAge(now.addingTimeInterval(-20), now: now) == "now")
        #expect(BoardFolders.compactAge(now.addingTimeInterval(-13 * 60), now: now) == "13m")
        #expect(BoardFolders.compactAge(now.addingTimeInterval(-2 * 3600 - 59), now: now) == "2h")
        #expect(BoardFolders.compactAge(now.addingTimeInterval(-6 * 86_400), now: now) == "6d")
        let older = now.addingTimeInterval(-30 * 86_400)
        #expect(BoardFolders.compactAge(older, now: now)
                == older.formatted(.dateTime.month(.abbreviated).day()))
        #expect(BoardFolders.compactAge(now.addingTimeInterval(120), now: now) == "now", "a clock skew is not negative")
    }
}

@Suite("BoardFunName")
struct BoardFunNameTests {

    @Test("a fun name is two words from the lists, and is recognised as one")
    func shape() {
        let name = BoardFunName.make()
        #expect(BoardFunName.isFunName(name))
        #expect(!BoardFunName.isFunName("geui"))
        #expect(!BoardFunName.isFunName("Cosmic Otter Extra"))
    }

    @Test("a name already taken is avoided while others are left")
    func avoidsTaken() {
        for _ in 0..<50 {
            #expect(BoardFunName.make(avoiding: ["Cosmic Otter"]) != "Cosmic Otter")
        }
    }
}
