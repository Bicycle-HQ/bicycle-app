import Foundation
import Testing
@testable import Base
@testable import Stage

// The URL a running px0 server is asked to open. px0 reads `path` and `line`
// from the query string once, when the page boots (web/src/main.js), so the
// whole request is what the Preview island loads — there is nothing to post
// afterwards. `path` is relative to the directory px0 was started in, which
// is the board's cwd.

@Suite("Px0Link")
struct Px0LinkTests {

    @Test("a file under the cwd becomes a relative path in the query")
    func relativePath() {
        let url = Px0Link.url(port: 7777, cwd: "/repo", path: "/repo/Sources/App/Loader.swift", lines: nil)
        #expect(url == "http://127.0.0.1:7777/?path=Sources/App/Loader.swift")
    }

    @Test("a line range sends its first line")
    func firstLineOfARange() {
        let url = Px0Link.url(port: 7777, cwd: "/repo", path: "/repo/Loader.swift", lines: 40...58)
        #expect(url == "http://127.0.0.1:7777/?path=Loader.swift&line=40")
    }

    @Test("spaces and non-ASCII are percent-encoded")
    func encodesTheQuery() {
        let url = Px0Link.url(
            port: 51234, cwd: "/repo", path: "/repo/a b/naïve file.txt", lines: 3...3
        )
        #expect(url == "http://127.0.0.1:51234/?path=a%20b/nai%CC%88ve%20file.txt&line=3")
        // Whatever it builds has to survive the policy a local preview is held to.
        #expect((try? PreviewURLPolicy.validatedURL(url ?? "")) != nil)
    }

    @Test("a trailing slash on the cwd does not leak into the path")
    func trailingSlashOnCwd() {
        let url = Px0Link.url(port: 7777, cwd: "/repo/", path: "/repo/Loader.swift", lines: nil)
        #expect(url == "http://127.0.0.1:7777/?path=Loader.swift")
    }

    @Test("a file outside the cwd, or either side missing, is nil")
    func outsideTheCwdIsNil() {
        #expect(Px0Link.url(port: 7777, cwd: "/repo", path: "/elsewhere/Loader.swift", lines: nil) == nil)
        // A sibling that only shares the cwd's name as a prefix is outside it.
        #expect(Px0Link.url(port: 7777, cwd: "/repo", path: "/repo-other/Loader.swift", lines: nil) == nil)
        // f57cd301: the directory itself is the folder view (px0's git diff view).
        #expect(Px0Link.url(port: 7777, cwd: "/repo", path: "/repo", lines: nil) == "http://127.0.0.1:7777/")
        #expect(Px0Link.url(port: 7777, cwd: "", path: "/repo/Loader.swift", lines: nil) == nil)
        #expect(Px0Link.url(port: 7777, cwd: "/repo", path: "", lines: nil) == nil)
        // A privileged port would be rejected by the preview policy anyway.
        #expect(Px0Link.url(port: 80, cwd: "/repo", path: "/repo/Loader.swift", lines: nil) == nil)
    }
}
