import Foundation
import Testing
@testable import Base
@testable import Perceive
@testable import TestSupport

// ⌘V on the board moved out of AppModel into Perceive's `PasteIntake`.

@MainActor
private final class FakePasteHost: PasteIntakeHost {
    var board = PasteClassifier.Pasteboard()
    var talking = false
    var refusals: [String] = []
    var kept: [(item: PastedItem, board: UUID)] = []
    var banners: [(item: PastedItem, talkIsOn: Bool)] = []
    var turns: [(text: String, context: String?)] = []
    var previews: [(url: URL, trust: PreviewTrust, board: UUID)] = []

    func openPastedPreview(_ item: PastedItem, url: URL, trust: PreviewTrust, boardID: UUID) {
        previews.append((url, trust, boardID))
    }

    func clipboard() -> PasteClassifier.Pasteboard { board }
    func showRefusal(_ reason: String) { refusals.append(reason) }
    func isTalking(boardID: UUID) -> Bool { talking }
    func updatePastedItem(_ item: PastedItem, for boardID: UUID) { kept.append((item, boardID)) }
    func showPasteBanner(_ item: PastedItem, talkIsOn: Bool, boardID: UUID) { banners.append((item, talkIsOn)) }
    func sendUserTurn(_ text: String, context: String?) async { turns.append((text, context)) }
}


/// Polls `condition` on the main actor until it holds or `seconds` pass.
@MainActor
private func poll(_ seconds: Double = 3, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@MainActor
@Suite("PasteIntake")
struct PasteIntakeTests {
    private static let link = "https://github.com/acme/app/pull/12"

    @Test("with Talk off a link is kept with a toast that says so, and no turn is sent")
    func talkOffKeeps() async {
        let host = FakePasteHost()
        host.board = PasteClassifier.Pasteboard(string: Self.link)
        let board = UUID()
        PasteIntake(host: host).paste(boardID: board)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(host.kept.map(\.item.text) == [Self.link])
        #expect(host.kept.first?.board == board)
        #expect(host.banners.map(\.talkIsOn) == [false])
        #expect(host.turns.isEmpty)
    }

    @Test("with Talk on this board the paste is a short turn carrying the whole paste as context")
    func talkOnSendsTurn() async {
        let host = FakePasteHost()
        host.board = PasteClassifier.Pasteboard(string: Self.link)
        host.talking = true
        let intake = PasteIntake(host: host)
        intake.paste(boardID: UUID())
        let polled1 = await poll { !host.turns.isEmpty }
        #expect(polled1)
        #expect(host.turns.first?.text == "[pasted] \(Self.link)")
        #expect(host.turns.first?.context == Self.link)
        #expect(host.banners.map(\.talkIsOn) == [true])
        #expect(host.previews.first?.url.absoluteString == Self.link)
        #expect(host.previews.first?.trust == .web)
    }

    @Test("pasting a public HTTPS page opens that page immediately with Talk off")
    func opensPublicPage() {
        let host = FakePasteHost()
        let url = "https://blog.exe.dev/etoomanythings"
        host.board = PasteClassifier.Pasteboard(string: url)
        let board = UUID()
        PasteIntake(host: host).paste(boardID: board)
        #expect(host.previews.first?.url.absoluteString == url)
        #expect(host.previews.first?.trust == .web)
        #expect(host.previews.first?.board == board)
        #expect(host.kept.first?.item.text == url)
        #expect(host.turns.isEmpty)
    }

    @Test("local links keep the local trust boundary", arguments: ["http://127.0.0.1:5173/", "https://localhost:8443/path", "http://[::1]:3000/"])
    func opensLocalPage(_ url: String) {
        let host = FakePasteHost()
        host.board = PasteClassifier.Pasteboard(string: url)
        PasteIntake(host: host).paste(boardID: UUID())
        #expect(host.previews.count == 1)
        #expect(host.previews.first?.trust == .local)
    }

    @Test("unsupported and malformed links remain context without opening a preview", arguments: ["http://example.com/page", "https://localhost/", "https://127.0.0.1:443/", "https://user:pass@example.com/", "javascript:alert(1)", "one two three"])
    func rejectsUnsafePreview(_ text: String) {
        let host = FakePasteHost()
        host.board = PasteClassifier.Pasteboard(string: text)
        PasteIntake(host: host).paste(boardID: UUID())
        #expect(host.previews.isEmpty)
        #expect(host.kept.count == 1)
    }

    @Test("pasted text is told to the model by its length")
    func textTurnText() {
        let item = PastedItem(kind: .text, text: "one two three", pullRequestNumber: nil, pastedAt: Date())
        #expect(PasteIntake.turnText(for: item) == "[pasted] text, \(item.wordCount) words")
    }

    @Test("an image is refused on the HUD, and an empty clipboard does nothing")
    func imageAndEmpty() {
        let host = FakePasteHost()
        let intake = PasteIntake(host: host)
        host.board = PasteClassifier.Pasteboard(holdsImageOrFile: true)
        intake.paste(boardID: UUID())
        #expect(host.refusals == [PasteClassifier.imageRefusal])
        host.board = PasteClassifier.Pasteboard()
        intake.paste(boardID: UUID())
        #expect(host.refusals.count == 1)
        #expect(host.kept.isEmpty)
        #expect(host.banners.isEmpty)
    }
}
