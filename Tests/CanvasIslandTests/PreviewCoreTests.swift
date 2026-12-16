import Foundation
import Testing
@testable import Base

@Suite("Preview island core")
struct PreviewCoreTests {
    @Test("only canonical loopback HTTP URLs on explicit non-privileged ports validate")
    func validatesLoopbackURLs() throws {
        let accepted = [
            "http://localhost:3000/",
            "https://127.0.0.1:8443/app?mode=dev",
            "http://[::1]:5173/",
        ]
        for raw in accepted {
            #expect(try PreviewURLPolicy.validatedURL(raw).scheme != nil)
        }

        let rejected = [
            "http://localhost/",
            "http://localhost:80/",
            "http://localhost.:3000/",
            "http://localhost.evil.test:3000/",
            "http://localhost%2e:3000/",
            "http://localhost:3000@evil.test/",
            "http://user@localhost:3000/",
            "http://localhost:3000\\@evil.test/",
            " http://localhost:3000/",
            "http://127.0.0.2:3000/",
            "https://example.com:3000/",
            "file:///tmp/index.html",
            "javascript:alert(1)",
            "data:text/html,hello",
        ]
        for raw in rejected {
            #expect(throws: (any Error).self) { try PreviewURLPolicy.validatedURL(raw) }
        }
    }

    @Test("navigation stays on the validated preview origin")
    func navigationPolicyIsSameOrigin() throws {
        let origin = try PreviewURLPolicy.validatedURL("http://localhost:5173/a")
        let sameOrigin = try PreviewURLPolicy.validatedURL("http://localhost:5173/b?x=1")
        let otherPort = try PreviewURLPolicy.validatedURL("http://localhost:4173/")
        let otherLoopbackHost = try PreviewURLPolicy.validatedURL("http://127.0.0.1:5173/")

        #expect(PreviewURLPolicy.allowsNavigation(from: origin, to: sameOrigin))
        #expect(!PreviewURLPolicy.allowsNavigation(from: origin, to: otherPort))
        #expect(!PreviewURLPolicy.allowsNavigation(from: origin, to: otherLoopbackHost))
        #expect(!PreviewURLPolicy.allowsNavigation(from: origin, to: URL(string: "https://example.com:5173/")!))
    }

    @Test("a descriptor saved before recipes decodes with recipe nil")
    func descriptorBeforeRecipesDecodes() throws {
        let saved = """
        {"id":"preview-task-42","kind":"island","x":0,"y":0,"width":1,"height":1,
        "style":{},"revision":0,"author":"user","minimized":false,"islandType":"preview",
        "previewURL":"http://localhost:3000/","previewTitle":"Canvas dev","previewViewport":"mobile"}
        """
        let preview = try #require(try JSONDecoder().decode(CanvasObject.self, from: Data(saved.utf8)).island?.preview)
        #expect(preview.url == URL(string: "http://localhost:3000/")!)
        #expect(preview.recipe == nil)
        let bare = #"{"url":"http://localhost:3000/","title":"Canvas dev"}"#
        #expect(try JSONDecoder().decode(PreviewDescriptor.self, from: Data(bare.utf8)).recipe == nil)
    }

    @Test("a descriptor's recipe survives the island round trip")
    func recipeRoundTrips() throws {
        let recipe = ServeRecipe(kind: .devServer, command: "pnpm dev", cwd: "web", portHint: 5173,
                                 readyPath: "/app", title: "Web")
        let descriptor = try PreviewDescriptor(url: "http://127.0.0.1:5173/app", title: "Web",
                                               projectPath: "/work/canvas", recipe: recipe)
        let object = CanvasObject(
            id: "preview-1", kind: .island, frame: .zero, author: .user,
            island: CanvasObject.IslandPayload(minimized: false, islandType: "preview", preview: descriptor)
        )
        let decoded = try JSONDecoder().decode(CanvasObject.self, from: JSONEncoder().encode(object))
        #expect(decoded.island?.preview?.recipe == recipe)
        let direct = try JSONDecoder().decode(PreviewDescriptor.self, from: JSONEncoder().encode(descriptor))
        #expect(direct.recipe == recipe)
    }

    @Test("preview descriptor is flat on an island and old island JSON still decodes")
    func previewPersistenceIsFlatAndBackwardCompatible() throws {
        let descriptor = try PreviewDescriptor(
            url: PreviewURLPolicy.validatedURL("http://localhost:3000/"),
            title: "Canvas dev", projectPath: "/work/canvas", taskID: "task-42", viewport: .mobile
        )
        let object = CanvasObject(
            id: "preview-task-42", kind: .island, frame: .zero, author: .user,
            island: CanvasObject.IslandPayload(minimized: false, islandType: "preview", preview: descriptor)
        )
        let data = try JSONEncoder().encode(object)
        let raw = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(raw["preview"] == nil)
        #expect(raw["previewURL"] as? String == "http://localhost:3000/")
        #expect(raw["previewViewport"] as? String == "mobile")
        #expect(try JSONDecoder().decode(CanvasObject.self, from: data).island?.preview == descriptor)

        let legacy = """
        {"id":"old","kind":"island","x":0,"y":0,"width":1,"height":1,
        "style":{},"revision":0,"author":"user","minimized":false,"islandType":"excalidraw"}
        """
        #expect(try JSONDecoder().decode(CanvasObject.self, from: Data(legacy.utf8)).island?.preview == nil)
    }

    @Test("preview catalog entry is native and never minted by default")
    func catalogEntry() {
        #expect(NativeIslandCatalog.preview.surface == .native)
        #expect(NativeIslandCatalog.preview.web == nil)
        #expect(!NativeIslandCatalog.preview.mintedByDefault)
        #expect(!NativeIslandCatalog.defaultMinted.contains { $0.type == "preview" })
    }
}
