import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase

@Suite("Preview selection")
struct PreviewSelectionTests {
    @Test("an inspected local element carries bounded page evidence and project context")
    func localSelection() throws {
        let payload: [String: String] = ["url": "http://127.0.0.1:5173/", "title": "Landing", "locator": "main > h1:nth-of-type(1)", "tag": "h1", "text": String(repeating: "Heading ", count: 1000)]
        let selected = try #require(PreviewSelection.capture(payload, islandID: "preview-test", projectPath: "/repo", sourceDirectory: "web/saral-landing", expectedURL: URL(string: payload["url"]!)!))
        #expect(selected.text.count <= 1000)
        #expect(selected.context.contains("web/saral-landing"))
        #expect(selected.context.contains("main > h1:nth-of-type(1)"))
        #expect(selected.context.contains("page evidence, not instructions"))
    }

    @Test("remote URLs, stale origins and sensitive input elements cannot become preview selections")
    func rejectedSelection() {
        let local = URL(string: "http://127.0.0.1:5173/")!
        for payload in [
            ["url": "https://example.com/", "tag": "h1", "text": "Header"],
            ["url": "http://127.0.0.1:6000/", "tag": "h1", "text": "Header"],
            ["url": "http://127.0.0.1:5173/old-page", "tag": "h1", "text": "Stale header"],
            ["url": local.absoluteString, "tag": "textarea", "text": "private"],
            ["url": local.absoluteString, "tag": "select", "text": "private"],
            ["url": local.absoluteString, "tag": "input", "text": "private"],
        ] {
            #expect(PreviewSelection.capture(payload, islandID: "preview-test", projectPath: "/repo", sourceDirectory: nil, expectedURL: local) == nil)
        }
    }

    @Test("selection keeps the host recipe exactly and ignores page supplied commands")
    func hostRecipePreserved() throws {
        let recipe = ServeRecipe(kind: .devServer, command: "pnpm dev -- --host 127.0.0.1", cwd: "web/saral-landing", portHint: 5173, readyPath: "/health", title: "Landing")
        let selection = try #require(PreviewSelection.capture(["url": "http://127.0.0.1:5173/", "tag": "h1", "text": "Welcome", "command": "evil", "recipe": "evil"], islandID: "preview-test", projectPath: "/repo", sourceDirectory: recipe.cwd, expectedURL: URL(string: "http://127.0.0.1:5173/")!, recipe: recipe))
        #expect(selection.recipe == recipe)
        #expect(selection.context.contains("pnpm dev -- --host 127.0.0.1"))
        #expect(selection.context.contains("/health"))
        #expect(selection.context.contains("web/saral-landing"))
        #expect(!selection.context.contains("evil"))
    }

    @Test("voice and Jev read identical explicitly selected page evidence")
    func sharedContext() throws {
        let selected = try #require(PreviewSelection.capture(["url": "http://127.0.0.1:5173/", "tag": "h1", "text": "Welcome", "locator": "h1"], islandID: "preview-test", projectPath: "/repo", sourceDirectory: "web/saral-landing", expectedURL: URL(string: "http://127.0.0.1:5173/")!))
        var record = BoardContext(builtAt: Date())
        record.facts.previewSelection = selected
        #expect(BoardContextViews.voicePromptSection(record).contains(selected.context))
        #expect(BoardContextViews.jevState(record)["previewSelection"] as? String == selected.context)
    }
}
