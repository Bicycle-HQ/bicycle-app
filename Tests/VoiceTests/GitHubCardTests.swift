import Foundation
import Testing
@testable import Base
@testable import Stage

@Suite("GitHub card")
struct GitHubCardTests {

    // MARK: - Recognising the link

    @Test("a pull request, an issue and a repository are recognised")
    func parsesKinds() {
        #expect(GitHubRef.parse("https://github.com/marmikcfc/geui/pull/28")
                == GitHubRef(owner: "marmikcfc", repo: "geui", kind: .pullRequest, number: 28))
        #expect(GitHubRef.parse("https://github.com/marmikcfc/geui/issues/7")
                == GitHubRef(owner: "marmikcfc", repo: "geui", kind: .issue, number: 7))
        #expect(GitHubRef.parse("https://github.com/marmikcfc/geui")
                == GitHubRef(owner: "marmikcfc", repo: "geui", kind: .repository, number: nil))
    }

    @Test("www, trailing tabs, queries and fragments still name the same thing")
    func parsesNoise() {
        let pr = GitHubRef(owner: "a", repo: "b", kind: .pullRequest, number: 3)
        #expect(GitHubRef.parse("https://www.github.com/a/b/pull/3") == pr)
        #expect(GitHubRef.parse("https://github.com/a/b/pull/3/files") == pr)
        #expect(GitHubRef.parse("https://github.com/a/b/pull/3#issuecomment-1") == pr)
        #expect(GitHubRef.parse("  https://github.com/a/b/pull/3?w=1 ") == pr)
        #expect(GitHubRef.parse("https://github.com/a/b.git")
                == GitHubRef(owner: "a", repo: "b", kind: .repository, number: nil))
    }

    @Test("other links, and GitHub pages that are not a PR, issue or repo, are not recognised")
    func rejects() {
        #expect(GitHubRef.parse("https://gitlab.com/a/b/pull/3") == nil)
        #expect(GitHubRef.parse("https://github.com/a") == nil)
        #expect(GitHubRef.parse("https://github.com/a/b/blob/main/README.md") == nil)
        #expect(GitHubRef.parse("https://github.com/a/b/pull/abc") == nil)
        #expect(GitHubRef.parse("https://github.com/settings/profile") == nil)
        #expect(GitHubRef.parse("not a url") == nil)
    }

    @Test("the GitHub CLI is asked for the fields the card shows")
    func arguments() {
        let pr = GitHubRef(owner: "a", repo: "b", kind: .pullRequest, number: 3)
        #expect(pr.cliArguments.prefix(3) == ["pr", "view", "https://github.com/a/b/pull/3"])
        #expect(pr.cliArguments.contains("--json"))
        let repo = GitHubRef(owner: "a", repo: "b", kind: .repository, number: nil)
        #expect(repo.cliArguments.prefix(3) == ["repo", "view", "a/b"])
    }

    // MARK: - Reading the CLI's answer

    static let prJSON = """
    {"number":28,"title":"Warm start","state":"OPEN","isDraft":false,"url":"https://github.com/a/b/pull/28",
     "author":{"login":"chinmay"},"body":"Makes it faster.","additions":120,"deletions":30,"changedFiles":4,
     "reviewDecision":"APPROVED",
     "statusCheckRollup":[
       {"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"},
       {"__typename":"CheckRun","status":"COMPLETED","conclusion":"FAILURE"},
       {"__typename":"CheckRun","status":"IN_PROGRESS","conclusion":""},
       {"__typename":"StatusContext","state":"SUCCESS"}]}
    """

    @Test("a pull request decodes with its stats, review and checks")
    func decodesPullRequest() throws {
        let ref = GitHubRef(owner: "a", repo: "b", kind: .pullRequest, number: 28)
        let at = Date(timeIntervalSince1970: 1000)
        let s = try GitHubSnapshot.decode(Data(Self.prJSON.utf8), ref: ref, fetchedAt: at)
        #expect(s.kind == .pullRequest)
        #expect(s.number == 28)
        #expect(s.title == "Warm start")
        #expect(s.state == .open)
        #expect(s.author == "chinmay")
        #expect(s.body == "Makes it faster.")
        #expect(s.additions == 120 && s.deletions == 30 && s.changedFiles == 4)
        #expect(s.reviewDecision == "APPROVED")
        #expect(s.checks == GitHubSnapshot.Checks(passed: 2, failed: 1, pending: 1))
        #expect(s.fetchedAt == at)
    }

    @Test("a draft or merged pull request says so")
    func decodesStates() throws {
        let ref = GitHubRef(owner: "a", repo: "b", kind: .pullRequest, number: 1)
        let draft = #"{"number":1,"title":"t","state":"OPEN","isDraft":true,"url":"u","body":""}"#
        let merged = #"{"number":1,"title":"t","state":"MERGED","isDraft":false,"url":"u","body":""}"#
        #expect(try GitHubSnapshot.decode(Data(draft.utf8), ref: ref, fetchedAt: .now).state == .draft)
        #expect(try GitHubSnapshot.decode(Data(merged.utf8), ref: ref, fetchedAt: .now).state == .merged)
    }

    @Test("an issue decodes with its labels and no PR stats")
    func decodesIssue() throws {
        let json = """
        {"number":7,"title":"Crash","state":"CLOSED","url":"https://github.com/a/b/issues/7",
         "author":{"login":"x"},"body":"b","labels":[{"name":"bug"},{"name":"p1"}]}
        """
        let ref = GitHubRef(owner: "a", repo: "b", kind: .issue, number: 7)
        let s = try GitHubSnapshot.decode(Data(json.utf8), ref: ref, fetchedAt: .now)
        #expect(s.state == .closed)
        #expect(s.labels == ["bug", "p1"])
        #expect(s.additions == nil && s.checks == nil)
    }

    @Test("a repository decodes with its description and stars")
    func decodesRepository() throws {
        let json = """
        {"nameWithOwner":"a/b","description":"A canvas","stargazerCount":42,"url":"https://github.com/a/b"}
        """
        let ref = GitHubRef(owner: "a", repo: "b", kind: .repository, number: nil)
        let s = try GitHubSnapshot.decode(Data(json.utf8), ref: ref, fetchedAt: .now)
        #expect(s.title == "a/b")
        #expect(s.body == "A canvas")
        #expect(s.stars == 42)
        #expect(s.number == nil)
    }

    @Test("an answer that is not the expected JSON is an error, not an empty card")
    func rejectsGarbage() {
        let ref = GitHubRef(owner: "a", repo: "b", kind: .pullRequest, number: 1)
        #expect(throws: (any Error).self) {
            try GitHubSnapshot.decode(Data("nope".utf8), ref: ref, fetchedAt: .now)
        }
    }

    // MARK: - On the board

    @Test("the card survives the journal: url and snapshot round-trip")
    func roundTrips() throws {
        let ref = GitHubRef(owner: "a", repo: "b", kind: .pullRequest, number: 28)
        let snapshot = try GitHubSnapshot.decode(Data(Self.prJSON.utf8), ref: ref,
                                                 fetchedAt: Date(timeIntervalSince1970: 1000))
        let object = CanvasObject(
            id: "g", kind: .island, frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
            label: "PR", author: .user,
            island: .init(minimized: false, islandType: NativeIslandCatalog.github.type,
                          github: GitHubCard(url: ref.url, snapshot: snapshot))
        )
        let decoded = try JSONDecoder().decode(CanvasObject.self, from: JSONEncoder().encode(object))
        #expect(decoded.island?.github == GitHubCard(url: ref.url, snapshot: snapshot))
    }

    @Test("the coordinator opens a loading card, then fills it")
    @MainActor
    func coordinatorFills() throws {
        let c = BoardCanvasCoordinator(boardID: UUID(), sessionID: "s", events: [], appendEvent: { _ in },
                                       narrationSink: { _ in }, sendToPage: { _, _ in })
        let ref = GitHubRef(owner: "a", repo: "b", kind: .pullRequest, number: 28)
        let opened = try c.addGitHubCard(url: ref.url, title: "a/b#28", id: "gh-1")
        #expect(opened.island?.islandType == NativeIslandCatalog.github.type)
        #expect(opened.island?.github?.snapshot == nil)

        let snapshot = try GitHubSnapshot.decode(Data(Self.prJSON.utf8), ref: ref, fetchedAt: .now)
        try c.setGitHubSnapshot(snapshot, islandID: "gh-1")
        #expect(c.document["gh-1"]?.island?.github?.snapshot == snapshot)
        #expect(c.document["gh-1"]?.label == "#28 Warm start")
    }
}
