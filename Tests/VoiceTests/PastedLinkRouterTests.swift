import Foundation
import Testing
@testable import Base
@testable import Stage

@Suite("Pasted link router")
@MainActor
struct PastedLinkRouterTests {

    final class FakeHandler: PastedLinkHandler {
        let host: String
        var opened: [(URL, String)] = []
        init(host: String) { self.host = host }
        func accepts(_ url: URL) -> Bool { url.host == host }
        func open(_ url: URL, islandID: String, on coordinator: BoardCanvasCoordinator) throws {
            opened.append((url, islandID))
        }
    }

    static func coordinator() -> BoardCanvasCoordinator {
        BoardCanvasCoordinator(boardID: UUID(), sessionID: "s", events: [], appendEvent: { _ in },
                               narrationSink: { _ in }, sendToPage: { _, _ in })
    }

    @Test("the first handler that accepts the link opens it, and no preview is made")
    func firstMatchWins() throws {
        let first = FakeHandler(host: "github.com")
        let second = FakeHandler(host: "github.com")
        let router = PastedLinkRouter(handlers: [first, second])
        let c = Self.coordinator()
        let url = URL(string: "https://github.com/a/b/pull/1")!
        try router.open(url, trust: .web, islandID: "i", on: c)
        #expect(first.opened.map(\.1) == ["i"])
        #expect(second.opened.isEmpty)
        #expect(c.document["i"] == nil)
    }

    @Test("a link no handler accepts opens the Preview island, titled by its host")
    func fallsBackToPreview() throws {
        let handler = FakeHandler(host: "linear.app")
        let router = PastedLinkRouter(handlers: [handler])
        let c = Self.coordinator()
        try router.open(URL(string: "https://example.com/x")!, trust: .web, islandID: "i", on: c)
        #expect(handler.opened.isEmpty)
        #expect(c.document["i"]?.island?.islandType == NativeIslandCatalog.preview.type)
        #expect(c.document["i"]?.label == "example.com")
    }

    @Test("the handler that takes a link is named without opening anything")
    func handlerFor() {
        let gh = FakeHandler(host: "github.com")
        let router = PastedLinkRouter(handlers: [gh])
        #expect(router.handler(for: URL(string: "https://github.com/a/b")!) === gh)
        #expect(router.handler(for: URL(string: "https://example.com")!) == nil)
    }
}
