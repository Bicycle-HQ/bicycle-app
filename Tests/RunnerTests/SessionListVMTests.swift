import Foundation
import Testing
import Base
import AssemblyCore

/// `SessionListVM`: the board list both hosts render. Runs on the Mac and, symlinked into PortableTests,
/// under wasmtime.
@Suite("SessionListVM: ordering, grouping and labels")
struct SessionListVMTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func id(_ n: Int) -> UUID {
        let digits = String(n)
        return UUID(uuidString: "00000000-0000-4000-8000-" + String(repeating: "0", count: 12 - digits.count) + digits)!
    }

    static func source(_ n: Int, _ title: String, folder: String = "", created: TimeInterval = -10_000,
                       updated: TimeInterval, archived: TimeInterval? = nil) -> SessionListVM.Source {
        SessionListVM.Source(id: id(n), title: title, folder: folder, createdAt: now.addingTimeInterval(created),
                             updatedAt: now.addingTimeInterval(updated),
                             archivedAt: archived.map { now.addingTimeInterval($0) })
    }

    @Test("rows newest first, ties to creation then id; folders by their newest row")
    func ordering() {
        let list = SessionListVM(sources: [
            Self.source(1, "old", folder: "/w/one", updated: -500),
            Self.source(2, "fresh", folder: "/w/one", updated: -100),
            Self.source(3, "other", folder: "/w/two", updated: -300),
            Self.source(4, "tie-older", folder: "/w/two", created: -900, updated: -300),
            Self.source(5, "tie-id", folder: "/w/two", created: -900, updated: -300),
        ], currentID: Self.id(1), now: Self.now)
        #expect(list.groups.map(\.name) == ["one", "two"])
        #expect(list.groups[0].rows.map(\.title) == ["fresh", "old"])
        #expect(list.groups[1].rows.map(\.title) == ["tie-older", "tie-id", "other"],
                "same time: newer creation first, then by id")
        #expect(list.groups[0].rows.map(\.isCurrent) == [false, true])
        #expect(list.currentID == Self.id(1))
        #expect(list.hasBoards)
    }

    @Test("grouping: no folder, held and archived boards, removed and closed folders")
    func grouping() {
        let sources = [
            Self.source(1, "loose", updated: -10),
            Self.source(2, "held", folder: "/w/a", updated: -20),
            Self.source(3, "shelved", folder: "/w/a", updated: -5, archived: -100),
            Self.source(4, "shelved later", folder: "/w/a", updated: -50, archived: -50),
            Self.source(5, "in removed", folder: "/w/gone", created: -9_000, updated: -1),
            Self.source(6, "in closed", folder: "/w/closed", updated: -30),
        ]
        let list = SessionListVM(sources: sources, currentID: nil, held: [Self.id(2)],
                                 hidden: ["/w/gone": Self.now.addingTimeInterval(-5_000)],
                                 collapsed: ["/w/closed"], now: Self.now)
        #expect(list.groups.map(\.name) == ["No folder", "closed"],
                "the held board's folder empties; the removed folder stays out")
        #expect(list.groups[0].id == "")
        #expect(list.groups.first { $0.id == "/w/closed" }?.collapsed == true)
        #expect(list.archived.map(\.title) == ["shelved later", "shelved"], "most recently archived first")

        let current = SessionListVM(sources: sources, currentID: Self.id(5), held: [Self.id(2)],
                                    hidden: ["/w/gone": Self.now.addingTimeInterval(-5_000)], now: Self.now)
        #expect(current.groups.map(\.name).contains("gone"), "a removed folder holding the open board is listed")

        let madeSince = SessionListVM(sources: sources + [Self.source(7, "new", folder: "/w/gone", created: -60, updated: -60)],
                                      currentID: nil, hidden: ["/w/gone": Self.now.addingTimeInterval(-5_000)],
                                      now: Self.now)
        #expect(madeSince.groups.map(\.name).contains("gone"), "a board made after the removal brings it back")

        let none = SessionListVM(sources: [Self.source(3, "shelved", updated: -5, archived: -100)],
                                 currentID: nil, now: Self.now)
        #expect(!none.hasBoards && none.groups.isEmpty && none.archived.count == 1)
    }

    @Test("a group shows five until expanded, and the current row past them")
    func more() {
        let sources = (1...8).map { Self.source($0, "b\($0)", folder: "/w/x", updated: -Double($0)) }
        let list = SessionListVM(sources: sources, currentID: Self.id(8), now: Self.now)
        let group = list.groups[0]
        #expect(group.hasMore)
        #expect(group.shown(expanded: false).map(\.title) == ["b1", "b2", "b3", "b4", "b5", "b8"])
        #expect(group.shown(expanded: true).count == 8)
    }

    @Test("labels: now, minutes, hours, days, then a date; a clock skew is now")
    func labels() {
        let now = Self.now
        #expect(SessionListVM.ageLabel(now.addingTimeInterval(-20), now: now) == "now")
        #expect(SessionListVM.ageLabel(now.addingTimeInterval(-13 * 60), now: now) == "13m")
        #expect(SessionListVM.ageLabel(now.addingTimeInterval(-2 * 3600 - 59), now: now) == "2h")
        #expect(SessionListVM.ageLabel(now.addingTimeInterval(-6 * 86_400), now: now) == "6d")
        #expect(SessionListVM.ageLabel(now.addingTimeInterval(120), now: now) == "now")
        let older = now.addingTimeInterval(-30 * 86_400)
        #expect(SessionListVM.ageLabel(older, now: now, dateLabel: { _ in "a date" }) == "a date")
        let label = SessionListVM.defaultDateLabel(older)
        #expect(label.split(separator: " ").count == 2 && label.hasPrefix("Dec"), "\(label): a month and a day")
        #expect(SessionListVM.folderName("/Users/me/repo") == "repo")
        #expect(SessionListVM.folderName("") == "No folder")
    }

    @Test("built from the engine's boards listing, it round-trips as JSON")
    func fromListing() throws {
        let listings = [
            BoardListing(boardID: Self.id(1), title: "A", updatedAt: "2026-11-18T10:00:00.000Z", islandCount: 1),
            BoardListing(boardID: Self.id(2), title: "B", updatedAt: "2026-11-18T11:00:00.000Z", islandCount: 0),
        ]
        let list = SessionListVM(listings: listings, currentID: Self.id(1),
                                 now: BoardTime.date("2026-11-18T11:30:00.000Z")!)
        #expect(list.groups.count == 1)
        #expect(list.groups[0].rows.map(\.title) == ["B", "A"])
        #expect(list.groups[0].rows.map(\.ageLabel) == ["30m", "1h"])
        #expect(list.groups[0].rows.map(\.isCurrent) == [false, true])
        let data = try JSONEncoder().encode(list)
        #expect(try JSONDecoder().decode(SessionListVM.self, from: data) == list)
    }
}
