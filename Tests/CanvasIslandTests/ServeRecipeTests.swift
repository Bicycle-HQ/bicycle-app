import Foundation
import Testing
@testable import Base

@Suite("Serve recipe")
struct ServeRecipeTests {
    private func tempProject() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("serve-recipe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("apps/web"),
                                                withIntermediateDirectories: true)
        return root
    }

    @Test("wire JSON decodes snake_case fields and defaults ready_path to /")
    func decodesWire() {
        let recipe = ServeRecipe.fromWire([
            "kind": "dev_server", "command": "pnpm dev", "cwd": "apps/web",
            "port_hint": 3000, "title": "Landing page",
        ])
        #expect(recipe == ServeRecipe(kind: .devServer, command: "pnpm dev", cwd: "apps/web",
                                      portHint: 3000, readyPath: "/", title: "Landing page"))
        #expect(ServeRecipe.fromWire(["kind": "rocket", "title": "x"]) == nil)
        #expect(ServeRecipe.fromWire(["kind": "mockup"]) == nil, "title is required")
    }

    @Test("a recipe cwd may not escape the project, by .., absolute path or symlink")
    func cwdMayNotEscapeProject() throws {
        let root = try tempProject()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"),
                                                   withDestinationURL: outside)
        for cwd in ["../", "apps/../../", outside.path, "link"] {
            let recipe = ServeRecipe(kind: .devServer, command: "pnpm dev", cwd: cwd, title: "t")
            #expect(throws: ServeRecipe.ValidationError.cwdEscapesProject) {
                try recipe.resolved(projectRoot: root.path)
            }
        }
        let ok = try ServeRecipe(kind: .devServer, command: "pnpm dev", cwd: "apps/web", title: "t")
            .resolved(projectRoot: root.path)
        #expect(ok.folder == root.appendingPathComponent("apps/web").resolvingSymlinksInPath().path)
    }

    @Test("command rules per kind, port and ready path bounds")
    func shapeRules() throws {
        let root = try tempProject().path
        #expect(throws: ServeRecipe.ValidationError.missingCommand) {
            try ServeRecipe(kind: .devServer, title: "t").resolved(projectRoot: root)
        }
        #expect(throws: ServeRecipe.ValidationError.unexpectedCommand) {
            try ServeRecipe(kind: .mockup, command: "npm run dev", title: "t").resolved(projectRoot: root)
        }
        #expect(throws: ServeRecipe.ValidationError.badPortHint) {
            try ServeRecipe(kind: .devServer, command: "pnpm dev", portHint: 80, title: "t").resolved(projectRoot: root)
        }
        #expect(throws: ServeRecipe.ValidationError.badReadyPath) {
            try ServeRecipe(kind: .devServer, command: "pnpm dev", readyPath: "http://evil", title: "t").resolved(projectRoot: root)
        }
        #expect(throws: ServeRecipe.ValidationError.emptyTitle) {
            try ServeRecipe(kind: .mockup, title: "  ").resolved(projectRoot: root)
        }
        // openSlide may omit its command; Task 5 detects it.
        _ = try ServeRecipe(kind: .openSlide, title: "Deck").resolved(projectRoot: root)
    }

    @Test("two recipes for the same folder and command share a key whatever their title or ready path")
    func keyIgnoresTitleAndPath() throws {
        let root = try tempProject().path
        let a = try ServeRecipe(kind: .devServer, command: "pnpm dev", cwd: "apps/web", readyPath: "/", title: "A").resolved(projectRoot: root)
        let b = try ServeRecipe(kind: .devServer, command: "pnpm dev", cwd: "apps/web/", readyPath: "/storybook", title: "B").resolved(projectRoot: root)
        #expect(a.key == b.key)
    }
}
