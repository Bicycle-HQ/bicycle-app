import Foundation
import Testing
@testable import Runtime

@Suite("open-slide")
struct OpenSlideTests {
    private func deck(lock: String?, deps: String = #""@open-slide/core":"^0.3.0""#, devScript: Bool = true,
                      under parent: String? = nil) throws -> URL {
        var base = FileManager.default.temporaryDirectory
        if let parent { base = base.appendingPathComponent("parent-\(UUID().uuidString)/\(parent)") }
        let root = base.appendingPathComponent("deck-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("slides"), withIntermediateDirectories: true)
        let scripts = devScript ? #""scripts":{"dev":"open-slide dev"},"# : ""
        try Data(#"{\#(scripts)"dependencies":{\#(deps)}}"#.utf8).write(to: root.appendingPathComponent("package.json"))
        if let lock { try Data().write(to: root.appendingPathComponent(lock)) }
        return root
    }

    /// The marker the open-slide inspector writes (packages/core/src/editing/comments.ts): `{/*
    /// @slide-comment id="c-<hex>" ts="<ISO>" text="<base64url(JSON {note, hint?})>" */}`.
    private func marker(_ note: String, id: String = "c-1a2b3c4d") -> String {
        let json = try! JSONSerialization.data(withJSONObject: ["note": note])
        let text = json.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return #"{/* @slide-comment id="\#(id)" ts="2026-10-08T10:00:00.000Z" text="\#(text)" */}"#
    }

    @Test("detects open-slide and picks the dev command from the lockfile")
    func detects() throws {
        #expect(OpenSlideProject.detect(folder: try deck(lock: "pnpm-lock.yaml"))?.devCommand == "pnpm dev")
        #expect(OpenSlideProject.detect(folder: try deck(lock: "yarn.lock"))?.devCommand == "yarn dev")
        #expect(OpenSlideProject.detect(folder: try deck(lock: "bun.lockb"))?.devCommand == "bun run dev")
        #expect(OpenSlideProject.detect(folder: try deck(lock: nil))?.devCommand == "npm run dev")
        #expect(OpenSlideProject.detect(folder: try deck(lock: nil, deps: #""react":"19""#)) == nil)
        #expect(OpenSlideProject.detect(folder: try deck(lock: nil, devScript: false)) == nil)
    }

    @Test("scans markers with file and line, skipping node_modules")
    func scans() throws {
        let root = try deck(lock: nil)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("slides/intro"), withIntermediateDirectories: true)
        let source = "export default 1\n    \(marker("shrink this title"))\n// @slide-comment a plain comment is not a marker\n"
        try Data(source.utf8).write(to: root.appendingPathComponent("slides/intro/index.tsx"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules/x"), withIntermediateDirectories: true)
        try Data("\(marker("not ours"))\n".utf8).write(to: root.appendingPathComponent("node_modules/x/a.js"))
        #expect(SlideCommentScanner.scan(root) == [SlideComment(file: "slides/intro/index.tsx", line: 2, text: "shrink this title")])
    }

    /// Writes one marker into `root` and waits up to 5 s for a reported list with one comment.
    private func watchForOneComment(in root: URL) async throws -> Bool {
        let seen = AsyncStream<[SlideComment]>.makeStream()
        let watcher = SlideCommentWatcher(folder: root) { seen.continuation.yield($0) }
        watcher.start(); defer { watcher.stop() }
        try await Task.sleep(nanoseconds: 300_000_000)
        try Data("\(marker("make it blue"))\n".utf8).write(to: root.appendingPathComponent("slides/02.tsx"))
        let stream = seen.stream
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await list in stream where list.count == 1 { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    @Test("the watcher reports a new marker after a write")
    func watches() async throws {
        let reported = try await watchForOneComment(in: try deck(lock: nil))
        #expect(reported, "no list with one comment within 5 s of the write")
    }

    @Test("a deck under a folder named dist still reports changes")
    func watchesUnderDist() async throws {
        let reported = try await watchForOneComment(in: try deck(lock: nil, under: "dist"))
        #expect(reported, "no list with one comment within 5 s of the write")
    }
}
