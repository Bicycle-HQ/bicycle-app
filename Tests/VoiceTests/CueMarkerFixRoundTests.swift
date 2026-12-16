import Foundation
import Testing
@testable import Base
@testable import Compose
@testable import Stage
@testable import TestSupport

// Markers stay in the text inside `LLMProcessor` while it streams, so every check there that reads the words
// (the spoken shape, the label stripper) reads them without the markers, and the canonicalizer leaves only
// the exact forms `⟨hl:KEY⟩` and `⟨hold⟩` for those checks.
extension CueMarkerTests {

    // MARK: - One canonical form inside LLMProcessor

    @Test("the canonicalizer writes every marker form as ⟨hl:KEY⟩, drops ⟨hold⟩ and malformed spans")
    func canonicalizerCanonicalizesEveryForm() {
        let input = "a 〈hl:f1〉b ⟨ hl: f2 ⟩c <hold>d ⟨hl:⟩ e ⟨hl:a b⟩ f."
        let expected = "a ⟨hl:f1⟩b ⟨hl:f2⟩c d e f."
        var whole = CueMarkerCanonicalizer()
        #expect(whole.feed(input) + whole.finish() == expected)
        var bySize = CueMarkerCanonicalizer()
        var out = ""
        for character in input { out += bySize.feed(String(character)) }
        out += bySize.finish()
        #expect(out == expected)
    }

    @Test("spoken shape: ordinal markers after cue markers still make a list for the island")
    func shapedListBehindMarkers() {
        var stream = SpokenShapeStream()
        var out = stream.feed("⟨hl:f1⟩First, the guard drops images. ⟨hl:f2⟩Second, the retry has no cap. ")
        out += stream.feed("⟨hl:f3⟩Third, the cap is missing. ")
        out += stream.finish()
        #expect(stream.islandItems == ["the guard drops images", "the retry has no cap", "the cap is missing"],
                "items: \(String(describing: stream.islandItems)) spoken: \(out)")
        #expect(!CueMarkers.strip(out).contains("Second"), "the items are not spoken: \(out)")
    }

    @Test("spoken shape: a marker's colon is not a list colon; nothing is lost and the gist is whole")
    func shapedMarkerColonIsNotAList() {
        var stream = SpokenShapeStream()
        var out = stream.feed("The fix has ⟨hl: f1⟩the guard, ⟨hl: f2⟩the retry and ⟨hl: f3⟩the cap. ")
        out += stream.finish()
        #expect(stream.islandItems == nil)
        #expect(CueMarkers.strip(out).trimmingCharacters(in: .whitespaces)
                == "The fix has the guard, the retry and the cap.", "spoken: \(out)")
    }

    @Test("spoken shape: a promise after a cue marker is still removed")
    func shapedPromiseBehindMarker() {
        var stream = SpokenShapeStream()
        var out = stream.feed("⟨hl:f1⟩Let me check the logs. The guard drops images. ")
        out += stream.finish()
        #expect(!out.contains("check"), "spoken: \(out)")
        #expect(CueMarkers.strip(out).contains("The guard drops images."))
    }

    @Test("spoken shape: cue markers in an ordinary sentence go on to the cue stage")
    func shapedKeepsMarkers() {
        var stream = SpokenShapeStream()
        var out = stream.feed("It copies the rows ⟨hl:f1⟩and re-mints ids. ")
        out += stream.finish()
        #expect(out.contains("⟨hl:f1⟩and re-mints"), "spoken: \(out)")
    }

    // MARK: - A second start inside one reply

    @Test("a second response start inside a reply flushes held text first; holds give no cue")
    func secondStartFlushesAndKeepsHold() async throws {
        let processor = CueProcessor(trace: { _ in })
        let recorder = Recorder()
        await Self.through(processor, [
            LLMResponseStartFrame(), LLMTextFrame(delta: "⟨hold⟩Gist is a <h"),
            LLMResponseStartFrame(), LLMTextFrame(delta: "ello. ⟨hold⟩More?"),
            LLMResponseEndFrame(stopReason: nil),
        ], into: recorder)
        let frames = await recorder.frames
        #expect(await recorder.texts.joined() == "Gist is a <hello. More?")
        let held = try #require(frames.firstIndex { ($0 as? LLMTextFrame)?.delta.hasSuffix("<h") == true },
                                "\(frames)")
        let secondStart = try #require(frames.indices.filter { frames[$0] is LLMResponseStartFrame }.last)
        #expect(held < secondStart, "the held text goes ahead of the start frame")
        #expect(frames.compactMap { $0 as? CueFrame }.isEmpty, "holds are off")
    }

    // MARK: - No long holds on text that is not a marker

    @Test("a bracket whose body cannot be a marker or a tag is released at once")
    func bracketReleasesAtOnce() {
        var stream = CueStream(table: Self.table(["f1"]))
        stream.replyStarted()
        #expect(stream.feed("x ⟨a") == [.text("x ")], "a tag-shaped body is held")
        #expect(stream.feed(" b") == [.text("a b")], "whitespace shows it is not a tag")
    }

    @Test("a character a key cannot hold, after hl:KEY, drops only the marker's start")
    func badCharacterDropsMarkerStart() {
        var stream = CueStream(table: Self.table(["f1"]))
        stream.replyStarted()
        #expect(stream.feed("See ⟨hl:f1, the") == [.text("See "), .text(", the")])
        var ascii = CueStream(table: Self.table(["f1"]))
        ascii.replyStarted()
        #expect(ascii.feed("See <hl:f1. Next") == [.text("See "), .text(". Next")])
    }

    // MARK: - Label stripper

    @Test("the label stripper skips leading cue markers and keeps them")
    func labelStripperSkipsMarkers() {
        #expect(LeadingLabelStripper.strip("⟨hl:f1⟩[Canvas] The guard.") == "⟨hl:f1⟩The guard.")
        #expect(LeadingLabelStripper.strip("⟨hold⟩ Canvas: Want more?") == "⟨hold⟩Want more?")
        #expect(LeadingLabelStripper.strip("⟨hl:f1⟩ Hello there.") == "⟨hl:f1⟩ Hello there.")
        var split = LeadingLabelStripper()
        var out = split.feed("⟨hl:")
        out += split.feed("f1⟩Canv")
        out += split.feed("as: hi")
        out += split.finish()
        #expect(out == "⟨hl:f1⟩hi")
    }

    // MARK: - Chain order

    @Test("chain order: the cue node ahead of the assistant aggregator keeps history clean")
    func chainOrderKeepsHistoryClean() async {
        let store = ConversationHistoryStore()
        await store.appendUser("why are images dropped?")
        let cue = CueProcessor(trace: { _ in })
        let replies = SpokenReplyHistory(store: store)
        let assistant = AssistantContextAggregator(replies: replies)
        let into = Push { frame, _ in _ = await assistant.process(frame, push: Push { _, _ in }) }
        for frame: any Frame in [
            CueTableFrame(table: Self.table(["f1"])), LLMResponseStartFrame(),
            LLMTextFrame(delta: "The guard ⟨hl:f"), LLMTextFrame(delta: "1⟩drops images. ⟨hold⟩Want the fix?"),
            LLMTextBlockEndFrame(), LLMResponseEndFrame(stopReason: nil),
        ] {
            if await cue.process(frame, push: into) == .pass { await into(frame) }
        }
        await replies.observe(TTSStoppedFrame())
        let reply = await store.messages.last { $0.role == .assistant }
        #expect(reply?.text == "The guard drops images. Want the fix?", "history: \(String(describing: reply?.text))")
    }
}

extension CueMarkerWiringTests {

    @Test("marker forms reach the shaper canonical, and the colon in ⟨hl: f1⟩ does not make a list")
    func markerColonThroughLLM() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(
            ["The fix has ⟨hl: f1⟩the guard, 〈hl:f2〉the retry and <hl:f1>the cap."])])
        let rig = try await Self.rig(sender: sender, size: 0, table: Self.table)
        let frames = await TurnProgramWiringTests.run("what is the fix?", rig: rig)
        let spoken = TurnProgramWiringTests.spoken(frames).trimmingCharacters(in: .whitespaces)
        #expect(spoken == "The fix has ⟨hl:f1⟩the guard, ⟨hl:f2⟩the retry and ⟨hl:f1⟩the cap.", "got \(spoken)")
    }

    @Test("a reply of markers alone before a recall counts as nothing said: the lookup line is spoken")
    func markerOnlyFirstPassSaysLookupLine() async throws {
        let retriever = RecallToolTests.RecordingRetriever([])
        let sender = ToolMarkupTests.TextsSender([
            RecallToolTests.toolStream(text: "⟨hl:f1⟩", tool: "recall", json: #"{"query": "image paste"}"#),
            ToolMarkupTests.textStream(["Right, that is working as designed."]),
        ])
        let router = TurnPathRound2Tests.MomentRouter(turns: [try TurnPathRound2Tests.respond(size: 0)])
        let rig = await TurnPathRound2Tests.rig(TurnPathRound2Tests.llm(sender: sender, router: router,
                                                                        retriever: retriever))
        let frames = await TurnPathRound2Tests.turn("how does paste work?", rig: rig)
        let spoken = TurnPathRound2Tests.spoken(frames)
        #expect(spoken.contains(ReplyProcessor.recallLookupLine), "spoken: \(spoken)")
        #expect(!CueMarkers.strip(spoken).contains("hl:"))
    }
}
