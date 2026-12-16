import Foundation
import Testing
import CoreGraphics
import ImageIO
@testable import Base
@testable import Runtime
@testable import Work
@testable import Compose
import Stage
@testable import KnowledgeBase

/// The read half of the fact store: turning a persisted `FactStoreDocument` into the context the voice loop
/// actually sends.
struct VoiceContextTests {

    static func tempDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("voicecontext-\(UUID().uuidString)", isDirectory: true)
    }

    static func document(
        sessionID: String = "s1",
        summaries: [Summary] = []
    ) -> FactStoreDocument {
        var metadata = MetadataBlock()
        metadata.productIntent = "A macOS menu-bar app for talking to running coding sessions"
        metadata.invariants = [
            Entry(id: "inv-01", text: "A card is persisted before its fact write is scheduled",
                  source: "OutcomeCoordinator.swift", addedAt: "2026-08-20T00:00:00Z", shortened: false)
        ]
        var doc = FactStoreDocument(
            sessionID: sessionID, repoPath: "/tmp/repo", metadata: metadata, metadataOrigin: .cache
        )
        doc.summaries = summaries
        return doc
    }

    static func summary(_ text: String, at: String) -> Summary {
        Summary(turnID: "turn-\(at)", at: at, kind: .dispatched, text: text)
    }

    // MARK: - The voice prompt

    /// The voice only talks.
    @Test("the prompt opens with the round 1 voice preamble, in the cached prefix")
    func promptOpensWithTheRoleStatement() throws {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        let assembled = try VoiceContext(store: store).assemble(sessionID: "s1")

        #expect(assembled.prompt.hasPrefix(VoiceContext.roleStatement),
                "the role statement is the first thing the model reads")
        let stable = String(assembled.prompt.prefix(assembled.cacheablePrefixLength))
        #expect(stable.hasPrefix(VoiceContext.roleStatement),
                "and it rides in the cached prefix, like every other rule")
        #expect(stable.contains("You are the voice of Bicycle."))
        #expect(stable.contains("Never read out a list."))
        #expect(stable.contains("Always reply in English, whatever language the person speaks or types in."))
        #expect(stable.contains("Never say you can't draw."))
        #expect(stable.contains("Never say you will send work; Bicycle offers that itself."))
        #expect(!stable.contains("You cannot draw"), "v59: the voice told the person Canvas can't draw")
        #expect(stable.contains("only if it is listed under Actions this turn"))
        #expect(!stable.contains(ReplyProcessor.instructionsHeader), "the turn plan line is added per turn, below the prefix")
    }

    @Test("the prompt no longer tells the voice to call draw, restyle_island or send_to_session")
    func promptNamesNoActionTools() throws {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        let assembled = try VoiceContext(store: store).assemble(sessionID: "s1")
        let stable = String(assembled.prompt.prefix(assembled.cacheablePrefixLength))
        for removed in ["send_to_session", "restyle_island", "120 spoken words", "Draw, diagram, map or visualize"] {
            #expect(!stable.contains(removed), "\(removed) is still in the prompt")
        }
    }

    // MARK: - The read path exists at all

    /// The plainest statement: a fact persisted by the write path must come back out of the read path.
    @Test("a fact persisted to the store appears in the assembled voice context")
    func persistedFactsReachTheContext() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FactStore(directory: dir)
        try store.save(Self.document(summaries: [Self.summary("renamed the coordinator", at: "2026-08-20T10:00:00Z")]))

        let context = try VoiceContext(store: store).assemble(sessionID: "s1")

        #expect(
            context.prompt.contains("A card is persisted before its fact write is scheduled"),
            "a metadata invariant written by the write path must be readable by the read path"
        )
        #expect(
            context.prompt.contains("renamed the coordinator"),
            "and so must a turn summary"
        )
    }

    /// A session with nothing recorded yet must produce usable context, not a throw and not an empty string.
    @Test("a session with no document yet yields usable context rather than throwing")
    func absentDocumentIsNotAFailure() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let context = try VoiceContext(store: FactStore(directory: dir)).assemble(sessionID: "never-seen")

        #expect(!context.prompt.isEmpty, "context must still be sendable")
        #expect(context.hasFacts == false, "and must say plainly that it is running without facts")
    }

    // MARK: - The latency tenet, as a testable property

    /// Metadata before summaries, always.
    @Test("metadata is laid out before summaries, so the stable half comes first")
    func metadataPrecedesSummaries() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FactStore(directory: dir)
        try store.save(Self.document(summaries: [Self.summary("did a thing", at: "2026-08-20T10:00:00Z")]))

        let prompt = try VoiceContext(store: store).assemble(sessionID: "s1").prompt

        let metadataAt = try #require(prompt.range(of: "# PROJECT"), "metadata section must be present")
        let summariesAt = try #require(prompt.range(of: "# RECENT WORK"), "summaries section must be present")
        #expect(
            metadataAt.lowerBound < summariesAt.lowerBound,
            "metadata must precede summaries or the cacheable prefix is worthless"
        )
    }

    /// The property the ordering exists to buy, stated directly: adding a turn must not disturb a single byte
    /// before the boundary.
    @Test("a new summary leaves the cacheable prefix byte-identical")
    func newSummaryDoesNotDisturbTheStablePrefix() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FactStore(directory: dir)
        let context = VoiceContext(store: store)

        try store.save(Self.document(summaries: [Self.summary("first turn", at: "2026-08-20T10:00:00Z")]))
        let before = try context.assemble(sessionID: "s1")

        // Exactly the change every single turn makes.
        try store.save(Self.document(summaries: [
            Self.summary("second turn", at: "2026-08-20T11:00:00Z"),
            Self.summary("first turn", at: "2026-08-20T10:00:00Z")
        ]))
        let after = try context.assemble(sessionID: "s1")

        #expect(before.cacheablePrefixLength > 0, "precondition: there is a prefix to cache")
        #expect(
            after.cacheablePrefixLength == before.cacheablePrefixLength,
            "the boundary itself must not move when only summaries change"
        )
        #expect(
            String(after.prompt.prefix(after.cacheablePrefixLength))
                == String(before.prompt.prefix(before.cacheablePrefixLength)),
            "a new turn must not invalidate the cached prefix -- that is the whole reason for the ordering"
        )
        #expect(after.prompt != before.prompt, "precondition: the volatile half really did change")
    }

    /// The prefix must actually be the metadata, not an accidental empty or whole-prompt range that would
    /// make the test above pass vacuously.
    @Test("the cacheable prefix covers the metadata and stops before the summaries")
    func cacheablePrefixIsExactlyTheStableHalf() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FactStore(directory: dir)
        try store.save(Self.document(summaries: [Self.summary("did a thing", at: "2026-08-20T10:00:00Z")]))

        let context = try VoiceContext(store: store).assemble(sessionID: "s1")
        let prefix = String(context.prompt.prefix(context.cacheablePrefixLength))

        #expect(prefix.contains("A card is persisted before its fact write is scheduled"),
                "the stable half must include the metadata")
        #expect(!prefix.contains("did a thing"), "and must stop before the volatile half")
        #expect(context.cacheablePrefixLength < context.prompt.count, "it is a prefix, not the whole prompt")
    }

    // MARK: - Falling back to what the repo already knows

    /// A session whose own document has no metadata yet must still answer from the repo's learned facts.
    /// Read-only on purpose.
    @Test("a session with no metadata of its own falls back to the repo's learned facts")
    func fallsBackToRepoCache() throws {
        let dir = Self.tempDirectory()
        let repoCacheDir = Self.tempDirectory()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: repoCacheDir)
        }

        let repoPath = "/tmp/some-repo-\(UUID().uuidString)"

        // The repo has been learned...
        var learned = MetadataBlock()
        learned.productIntent = "A marketplace of reusable skills"
        learned.invariants = [Entry(id: "inv-1", text: "REPO-LEARNED-MARKER", source: "README.md",
                                    addedAt: "2026-08-20T00:00:00Z")]
        try MetadataCache(directory: repoCacheDir).store(learned, forRepoPath: repoPath)

        // ...but this session's own document has never had a turn.
        let store = FactStore(directory: dir)
        try store.save(FactStoreDocument(sessionID: "fresh", repoPath: repoPath, metadataOrigin: .pending))

        let context = try VoiceContext(store: store, repoCache: MetadataCache(directory: repoCacheDir))
            .assemble(sessionID: "fresh")

        #expect(context.hasFacts, "the repo is understood, so the session is not answering blind")
        #expect(context.prompt.contains("REPO-LEARNED-MARKER"),
                "the learned facts must reach the context, not merely exist on disk")
        #expect(context.prompt.contains("A marketplace of reusable skills"))
    }

    /// The session's own metadata wins when it has some — it is newer and has had this session's own ops
    /// applied to it.
    @Test("a session's own metadata is preferred over the repo cache")
    func sessionMetadataWinsOverCache() throws {
        let dir = Self.tempDirectory()
        let repoCacheDir = Self.tempDirectory()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: repoCacheDir)
        }
        let repoPath = "/tmp/some-repo-\(UUID().uuidString)"

        var stale = MetadataBlock()
        stale.invariants = [Entry(id: "old", text: "REPO-CACHE-VERSION", source: "README.md",
                                  addedAt: "2026-08-20T00:00:00Z")]
        try MetadataCache(directory: repoCacheDir).store(stale, forRepoPath: repoPath)

        var own = MetadataBlock()
        own.invariants = [Entry(id: "new", text: "SESSION-OWN-VERSION", source: "README.md",
                                addedAt: "2026-08-20T01:00:00Z")]
        let store = FactStore(directory: dir)
        try store.save(FactStoreDocument(sessionID: "s1", repoPath: repoPath,
                                         metadata: own, metadataOrigin: .cache))

        let prompt = try VoiceContext(store: store, repoCache: MetadataCache(directory: repoCacheDir))
            .assemble(sessionID: "s1").prompt

        #expect(prompt.contains("SESSION-OWN-VERSION"))
        #expect(!prompt.contains("REPO-CACHE-VERSION"), "the session's own ops must not be overwritten by the cache")
    }

    /// A session with no metadata AND no repo cache is still the honest "running blind" case.
    @Test("no session metadata and no repo cache still reports running without facts")
    func noCacheStillReportsBlind() throws {
        let dir = Self.tempDirectory()
        let repoCacheDir = Self.tempDirectory()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: repoCacheDir)
        }
        let store = FactStore(directory: dir)
        try store.save(FactStoreDocument(sessionID: "blank", repoPath: "/tmp/never-learned",
                                         metadataOrigin: .pending))

        let context = try VoiceContext(store: store, repoCache: MetadataCache(directory: repoCacheDir))
            .assemble(sessionID: "blank")

        #expect(context.hasFacts == false)
    }

    // MARK: - It is a conversation, not a document

    /// The context must tell the model it is being SPOKEN to.
    @Test("the context instructs the model to answer as speech, briefly")
    func contextAsksForSpokenBrevity() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FactStore(directory: dir)
        try store.save(Self.document(summaries: [Self.summary("did a thing", at: "2026-08-20T10:00:00Z")]))

        let prompt = try VoiceContext(store: store).assemble(sessionID: "s1").prompt.lowercased()

        #expect(prompt.contains("spoken") || prompt.contains("aloud") || prompt.contains("voice"),
                "the model has to know its answer will be heard, not read")
        #expect(prompt.contains("sentence"), "and be told roughly how long that means")
        #expect(prompt.contains("markdown") || prompt.contains("heading") || prompt.contains("bullet"),
                "formatting has to be ruled out explicitly — it cannot be spoken")
    }

    /// That instruction is constant, so it belongs in the CACHED half.
    @Test("the spoken-answer instruction sits inside the cacheable prefix")
    func brevityInstructionIsCached() throws {
        let dir = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FactStore(directory: dir)
        try store.save(Self.document(summaries: [Self.summary("did a thing", at: "2026-08-20T10:00:00Z")]))

        let context = try VoiceContext(store: store).assemble(sessionID: "s1")
        let cached = String(context.prompt.prefix(context.cacheablePrefixLength)).lowercased()

        #expect(cached.contains("sentence"), "a constant instruction must not be re-sent every turn")
    }

    // MARK: - The canvas block

    @Test("a non-empty canvas summary rides below the cache boundary, under its preface")
    func canvasBlockIsVolatile() throws {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        let summary = "nodes: auth \"AuthService\"\nedges: auth -> store"
        let assembled = try VoiceContext(store: store).assemble(sessionID: "s1", canvas: summary)
        let stable = String(assembled.prompt.prefix(assembled.cacheablePrefixLength))
        let volatilePart = String(assembled.prompt.dropFirst(assembled.cacheablePrefixLength))
        // "AuthService", not "auth": 's role statement names the author as one of the three models, so the
        // shorter needle matched the word "author" in the prefix rather than the canvas node it was written
        // for.
        #expect(!stable.contains("AuthService"), "canvas state must never invalidate the cached prefix")
        #expect(!stable.contains(summary), "and none of the summary's lines either")
        #expect(volatilePart.contains("On the canvas now"))
        #expect(volatilePart.contains(summary))
    }

    @Test("an empty or absent canvas adds nothing")
    func emptyCanvasAddsNothing() throws {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        let context = VoiceContext(store: store)
        let without = try context.assemble(sessionID: "s1")
        let withEmpty = try context.assemble(sessionID: "s1", canvas: "")
        #expect(without == withEmpty)
        #expect(!without.prompt.contains("On the canvas now"))
    }

    // MARK: - What is selected on the sketch

    /// "Go inside that one" only resolves if the prompt says which one that is.
    @Test("a selected sketch node adds one line to the canvas block, below the cache boundary")
    func sketchSelectionRidesInTheCanvasBlock() throws {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        let summary = "nodes: retrieval \"Retrieval\"\nedges: retrieval -> store"

        let assembled = try VoiceContext(store: store).assemble(
            sessionID: "s1", canvas: summary,
            sketchSelection: [SketchSelection(id: "retrieval", label: "Retrieval")]
        )
        let stable = String(assembled.prompt.prefix(assembled.cacheablePrefixLength))
        let volatilePart = String(assembled.prompt.dropFirst(assembled.cacheablePrefixLength))

        #expect(volatilePart.contains("Selected on the sketch: Retrieval (retrieval)"))
        #expect(!stable.contains("Selected on the sketch"))
        let nodeList = try #require(volatilePart.range(of: summary))
        let selection = try #require(volatilePart.range(of: "Selected on the sketch"))
        #expect(selection.lowerBound > nodeList.lowerBound, "the line comes after the node list it names")
    }

    /// The block is a handle for what to talk about, not a transcript of every click: three lines is the cap.
    @Test("at most three selected nodes are listed")
    func sketchSelectionIsCappedAtThree() throws {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        let selected = (1...5).map { SketchSelection(id: "n\($0)", label: "Node \($0)") }

        let assembled = try VoiceContext(store: store).assemble(
            sessionID: "s1", canvas: "nodes: n1 \"Node 1\"", sketchSelection: selected
        )

        let lines = assembled.prompt.split(separator: "\n").filter { $0.contains("Selected on the sketch") }
        #expect(lines.count == 3)
        #expect(assembled.prompt.contains("Selected on the sketch: Node 3 (n3)"))
        #expect(!assembled.prompt.contains("Node 4"))
    }

    @Test("no selection adds nothing, and a selection leaves the cacheable prefix alone")
    func noSketchSelectionAddsNothing() throws {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        let context = VoiceContext(store: store)
        let summary = "nodes: retrieval \"Retrieval\""

        let without = try context.assemble(sessionID: "s1", canvas: summary)
        let with = try context.assemble(
            sessionID: "s1", canvas: summary,
            sketchSelection: [SketchSelection(id: "retrieval", label: "Retrieval")]
        )

        #expect(!without.prompt.contains("Selected on the sketch"))
        #expect(with.cacheablePrefixLength == without.cacheablePrefixLength)
        #expect(String(with.prompt.prefix(with.cacheablePrefixLength))
            == String(without.prompt.prefix(without.cacheablePrefixLength)))
    }

    // MARK: - Recent user drawing

    @Test("recent user-drawing sentences ride below the cache boundary, after the canvas block and before the in-flight block")
    func recentUserDrawingIsVolatileAndOrdered() throws {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        let canvasSummary = "nodes: auth \"AuthService\""
        let sentences = ["user moved the Login Flow node", "user connected AuthService to Session Store"]
        let assembled = try VoiceContext(store: store).assemble(
            sessionID: "s1", inFlight: "send_to_session (Claude), running 1m: which files call ProcessRunner?",
            canvas: canvasSummary, recentUserDrawing: sentences
        )
        let stable = String(assembled.prompt.prefix(assembled.cacheablePrefixLength))
        let volatilePart = String(assembled.prompt.dropFirst(assembled.cacheablePrefixLength))
        #expect(!stable.contains("user connected AuthService"), "narration must never invalidate the cached prefix")
        for sentence in sentences {
            #expect(volatilePart.contains(sentence))
        }
        #expect(volatilePart.contains("What the user just did on the canvas, newest last"))

        let canvasRange = volatilePart.range(of: "On the canvas now")!
        let drawingRange = volatilePart.range(of: "What the user just did on the canvas")!
        let inFlightRange = volatilePart.range(of: "In flight right now")!
        #expect(canvasRange.lowerBound < drawingRange.lowerBound, "after the canvas block")
        #expect(drawingRange.lowerBound < inFlightRange.lowerBound, "before the in-flight block")

        // Newest last, printed one per line in the order given.
        let firstIndex = volatilePart.range(of: sentences[0])!.lowerBound
        let secondIndex = volatilePart.range(of: sentences[1])!.lowerBound
        #expect(firstIndex < secondIndex)
    }

    @Test("nil or empty recent user-drawing produces a byte-identical prompt to today")
    func recentUserDrawingAbsentIsIdentical() throws {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        let context = VoiceContext(store: store)
        let without = try context.assemble(sessionID: "s1", canvas: "nodes: auth")
        let withNil = try context.assemble(sessionID: "s1", canvas: "nodes: auth", recentUserDrawing: nil)
        let withEmpty = try context.assemble(sessionID: "s1", canvas: "nodes: auth", recentUserDrawing: [])
        #expect(without == withNil)
        #expect(without == withEmpty)
        #expect(!without.prompt.contains("What the user just did on the canvas"))
    }

    // MARK: - The current-state block

    /// It is fixed for one conversation — read once at build time, off the main actor — so it belongs ABOVE
    /// the boundary, beside the resumed summary, where it caches with the preamble instead of invalidating
    /// the prefix on every turn.
    @Test("the current-state block rides in the cacheable prefix, under its own preface")
    func currentStateRidesInTheCachedHalf() throws {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        let assembled = try VoiceContext(store: store).assemble(
            sessionID: "s1",
            currentState: CurrentState(branch: "integration-voi53-77",
                                       pullRequests: [.init(number: 22, title: "the comprehension gate",
                                                            headRefName: "integration-voi53-77")])
        )
        let stable = String(assembled.prompt.prefix(assembled.cacheablePrefixLength))
        #expect(stable.contains("Current state of the repository, for resolving what the person names"))
        #expect(stable.contains("Branch: integration-voi53-77"))
        #expect(stable.contains("PR #22"))
    }

    /// A reader that found nothing — no git, no `gh`, a checkout that is not a repository — costs the prompt
    /// nothing at all.
    @Test("no current state produces a byte-identical prompt to today")
    func currentStateAbsentIsIdentical() throws {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        let context = VoiceContext(store: store)
        let without = try context.assemble(sessionID: "s1")
        let withNil = try context.assemble(sessionID: "s1", currentState: nil)
        #expect(without == withNil)
        #expect(!without.prompt.contains("Current state of the repository"))
    }

    /// The block is in the cached prefix of every request of a conversation, so its ceiling is a latency
    /// budget rather than a tidiness rule.
    @Test("the block in the prompt is capped at two kilobytes")
    func currentStateIsCapped() throws {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        let huge = CurrentState(
            branch: "main",
            tickets: (1...80).map { "VOI-\($0)" },
            pullRequests: (1...30).map {
                .init(number: $0, title: String(repeating: "a long title ", count: 8), headRefName: "b-\($0)")
            },
            whereTheCodeIs: (1...40).map { "| row \($0) | a long state beside it |" }.joined(separator: "\n")
        )
        let plain = try VoiceContext(store: store).assemble(sessionID: "s1")
        let withBlock = try VoiceContext(store: store).assemble(sessionID: "s1", currentState: huge)
        #expect(withBlock.prompt.count - plain.prompt.count
                <= CurrentState.maximumRenderedCharacters + 2, "the block plus its blank line, and no more")
    }

    // MARK: - What the person pasted

    private func context() throws -> VoiceContext {
        let dir = Self.tempDirectory()
        let store = FactStore(directory: dir)
        try store.save(Self.document())
        return VoiceContext(store: store)
    }

    @Test("no paste adds nothing at all")
    func noPasteAddsNothing() throws {
        let assembled = try context().assemble(sessionID: "s1")
        #expect(!assembled.prompt.contains("The user pasted"))
        #expect(!assembled.prompt.contains("do not repeat it in the brief"))
    }

    @Test("a pasted link is named, and told to be what \"this\" means")
    func pastedLinkPreface() throws {
        let assembled = try context().assemble(
            sessionID: "s1",
            pastedItem: PastedItem(kind: .link, text: "https://example.com/a")
        )
        let volatilePart = String(assembled.prompt.dropFirst(assembled.cacheablePrefixLength))
        #expect(volatilePart.contains("The user pasted a link: https://example.com/a"))
        #expect(!volatilePart.contains("(pull request"))
        #expect(volatilePart.contains(
            "Treat it as the thing they mean by \"this\" or \"it\". When you send it to a "
            + "session, the pasted content is attached in full; do not repeat it in the brief."))
    }

    @Test("a pasted pull request link says which pull request it is")
    func pastedPullRequestPreface() throws {
        let assembled = try context().assemble(
            sessionID: "s1",
            pastedItem: PastedItem(kind: .link, text: "https://github.com/a/b/pull/22",
                                   pullRequestNumber: 22)
        )
        #expect(assembled.prompt.contains(
            "The user pasted a link: https://github.com/a/b/pull/22 (pull request 22)"))
    }

    @Test("short pasted text rides in whole")
    func shortPastedTextIsVerbatim() throws {
        let body = "Retrieval happens before ranking.\nRanking is a second model."
        let assembled = try context().assemble(
            sessionID: "s1", pastedItem: PastedItem(kind: .text, text: body))
        #expect(assembled.prompt.contains(body))
        #expect(!assembled.prompt.contains("words of text"))
    }

    @Test("long pasted text rides as a word count and its first two lines")
    func longPastedTextIsAbbreviated() throws {
        let body = "First line here.\nSecond line here.\nThird line here.\n"
            + String(repeating: "filler word ", count: 200)
        #expect(body.count > 600, "precondition: this is over the verbatim ceiling")
        let assembled = try context().assemble(
            sessionID: "s1", pastedItem: PastedItem(kind: .text, text: body))

        #expect(assembled.prompt.contains("The user pasted 409 words of text. It begins:"))
        #expect(assembled.prompt.contains("First line here.\nSecond line here."))
        #expect(!assembled.prompt.contains("Third line here."),
                "only the first two lines — the whole thing rides on the brief, not on every turn")
    }

    @Test("the paste sits below the cache boundary and leaves the prefix untouched")
    func pasteIsBelowTheCacheBoundary() throws {
        let context = try context()
        let without = try context.assemble(sessionID: "s1")
        let with = try context.assemble(
            sessionID: "s1", pastedItem: PastedItem(kind: .link, text: "https://example.com/a"))

        #expect(with.cacheablePrefixLength == without.cacheablePrefixLength)
        #expect(String(with.prompt.prefix(with.cacheablePrefixLength))
            == String(without.prompt.prefix(without.cacheablePrefixLength)))
        #expect(!String(with.prompt.prefix(with.cacheablePrefixLength)).contains("The user pasted"))
    }
}

/// 's first leftover: *"the person can ask what is still running."*
@Suite("The in-flight block")
struct VoiceContextInFlightTests {

    private func store() throws -> FactStore {
        let store = FactStore(directory: VoiceContextTests.tempDirectory())
        try store.save(VoiceContextTests.document())
        return store
    }

    private static let block = """
        send_to_session (Claude), running 1m 20s: which files call ProcessRunner?
        work sent 3m ago, not finished: add a hello.txt containing hi
        """

    @Test("the block is in the prompt when something is running, with the instruction that frames it")
    func presentWhenGiven() throws {
        let assembled = try VoiceContext(store: try store())
            .assemble(sessionID: "s1", inFlight: Self.block)
        #expect(assembled.prompt.contains("send_to_session (Claude), running 1m 20s: which files call ProcessRunner?"))
        #expect(assembled.prompt.contains("work sent 3m ago, not finished"))
        // Without the framing the model reads a list of strings and has no reason to prefer it over sending a
        // second agent to find out.
        #expect(assembled.prompt.contains("In flight right now"))
        #expect(assembled.prompt.contains("do not start another one for the same question"))
    }

    @Test("a quiet conversation carries no block and no heading for one")
    func absentWhenNil() throws {
        let assembled = try VoiceContext(store: try store()).assemble(sessionID: "s1")
        #expect(!assembled.prompt.contains("\nIn flight right now —"),
                "an empty heading every turn is the same cost for none of the benefit")
    }

    /// The one property that no output test would ever catch.
    @Test("the cacheable prefix is byte-identical with and without the block")
    func theStableHalfDoesNotMove() throws {
        let voiceContext = VoiceContext(store: try store())
        let quiet = try voiceContext.assemble(sessionID: "s1", conversationSummary: "we were fixing upload retries")
        let busy = try voiceContext.assemble(sessionID: "s1", conversationSummary: "we were fixing upload retries",
                                             inFlight: Self.block)

        #expect(quiet.cacheablePrefixLength == busy.cacheablePrefixLength)
        #expect(String(quiet.prompt.prefix(quiet.cacheablePrefixLength))
                == String(busy.prompt.prefix(busy.cacheablePrefixLength)))
        #expect(busy.prompt.count > quiet.prompt.count, "the block went somewhere")

        // And it is genuinely below the line, not merely the same length.
        let volatileHalf = String(busy.prompt.dropFirst(busy.cacheablePrefixLength))
        #expect(volatileHalf.contains("In flight right now"))
    }

    @Test("the in-flight block tells the model to answer from the list")
    func thePolicyRidesWithTheBlock() throws {
        let assembled = try VoiceContext(store: try store()).assemble(sessionID: "s1", inFlight: Self.block)
        let volatileHalf = String(assembled.prompt.dropFirst(assembled.cacheablePrefixLength))
        #expect(volatileHalf.contains("answer from this if asked what is running"))
    }

    @Test("the voice prompt says Canvas can always send work to the agent")
    func voiceNeverSaysItCannotDispatch() {
        #expect(VoiceContext.roleStatement.contains("Bicycle can always send work to the agent"))
        #expect(VoiceContext.roleStatement.contains("Never say you can't make a change or start an agent"))
    }

    @Test("the island author reads what the voice model was given this turn")
    func authorReadsVoiceContext() {
        let material = AuthoringRunner.voiceTurnMaterial(
            outline: "It is a voice app.", context: VoiceTurnContext(blocks: "RECENT WORK: the readme changed."))
        #expect(material.contains("RECENT WORK: the readme changed."))
    }

    // MARK: - The laser (pointing while speaking)

    @Test("a turn image's prompt line rides below the cache boundary")
    func turnImageLineRidesBelowTheBoundary() throws {
        let store = FactStore(directory: VoiceContextTests.tempDirectory())
        try store.save(VoiceContextTests.document())
        let assembled = try VoiceContext(store: store).assemble(
            sessionID: "s1", canvas: "nodes: auth \"Auth service\"", turnImageLines: [TurnAttachment.laserShot])
        let stable = String(assembled.prompt.prefix(assembled.cacheablePrefixLength))
        let volatilePart = String(assembled.prompt.dropFirst(assembled.cacheablePrefixLength))

        #expect(!stable.contains(TurnAttachment.laserShot))
        #expect(volatilePart.contains(TurnAttachment.laserShot))
    }

    @Test("no turn image, no laser line")
    func noLaserNoLine() throws {
        let store = FactStore(directory: VoiceContextTests.tempDirectory())
        try store.save(VoiceContextTests.document())
        let assembled = try VoiceContext(store: store).assemble(sessionID: "s1", canvas: "nodes: a")
        #expect(!assembled.prompt.contains(TurnAttachment.laserShot))
    }

    // MARK: - Laser targets: text when sure, the screenshot when not

    static let laserConfident = LaserResolution(
        targets: [LaserTarget(id: "A", label: "A", how: .circled)], confident: true, reason: "ok")
    static let laserUnsure = LaserResolution(
        targets: [LaserTarget(id: "B", label: "B", how: .touched)], confident: false, reason: "ambiguous")

    /// A real 4×4 PNG, so the turn image's downscale can read it.
    static func laserPNG() -> Data {
        let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 1, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    @Test("a confident laser sends a Pointed at line and no turn image")
    func confidentLaserSendsText() throws {
        let marks = LaserMarks(strokeCount: 1, imagePNG: Self.laserPNG(), resolution: Self.laserConfident)
        let attachment = try #require(TurnAttachment.marked(marks, folder: VoiceContextTests.tempDirectory()))
        #expect(attachment.parts.allSatisfy { $0.image == nil })
        let lines = attachment.parts.map(\.line)
        #expect(lines == ["Pointed at with the laser: A (A) [circled]"])
        let store = FactStore(directory: VoiceContextTests.tempDirectory())
        try store.save(VoiceContextTests.document())
        let assembled = try VoiceContext(store: store).assemble(sessionID: "s1", canvas: "nodes: a",
                                                                turnImageLines: lines)
        let volatilePart = String(assembled.prompt.dropFirst(assembled.cacheablePrefixLength))
        #expect(volatilePart.contains("Pointed at with the laser: A (A) [circled]"))
        #expect(!assembled.prompt.contains(TurnAttachment.laserShot))
    }

    @Test("an unsure laser sends the image with hint lines")
    func unsureLaserSendsImageAndHints() throws {
        let marks = LaserMarks(strokeCount: 1, imagePNG: Self.laserPNG(), resolution: Self.laserUnsure)
        let attachment = try #require(TurnAttachment.marked(marks, folder: VoiceContextTests.tempDirectory()))
        #expect(attachment.parts.contains { $0.image != nil })
        #expect(attachment.parts.filter { $0.image == nil }.map(\.line)
            == ["Maybe pointed at with the laser (check the screenshot): B (B) [touched]"])
    }
}
