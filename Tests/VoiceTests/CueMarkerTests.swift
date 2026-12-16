import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import Compose
@testable import TestSupport

// The voice model writes ⟨hl:KEY⟩ before the words about a block and ⟨hold⟩ before its nudge question.
struct CueMarkerTests {

    // MARK: - Rig

    static let island = "answer-1"
    static func table(_ keys: [String]) -> CueTable {
        CueTable(rows: keys.map { CueTable.Row(key: $0, address: Address(surface: island, part: $0), label: $0) })
    }
    static func show(_ key: String) -> CueFrame.Kind { .show(Address(surface: island, part: key)) }

    /// The clean text and the cues a stream gives for these pieces.
    static func run(_ pieces: [String], table: CueTable?) -> (text: String, cues: [(CueFrame.Kind, Int)]) {
        var stream = CueStream(table: table)
        stream.replyStarted()
        var outputs: [CueStream.Output] = []
        for piece in pieces { outputs += stream.feed(piece) }
        outputs += stream.replyEnded()
        var text = ""
        var cues: [(CueFrame.Kind, Int)] = []
        for output in outputs {
            switch output {
            case let .text(value): text += value
            case let .cue(kind, offset): cues.append((kind, offset))
            }
        }
        return (text, cues)
    }

    // MARK: - CueParser / CueStream (tests 1–10)

    @Test("1: a show marker is removed and cues the words after it")
    func showMarker() {
        let result = Self.run(["It copies the rows ⟨hl:f1⟩and re-mints ids."], table: Self.table(["f1"]))
        #expect(result.text == "It copies the rows and re-mints ids.")
        #expect(result.cues.count == 1)
        #expect(result.cues.first?.0 == Self.show("f1"))
        #expect(result.cues.first?.1 == 19)
    }

    @Test("2: fed one character at a time, the same text and offsets")
    func oneCharacterAtATime() {
        let text = "It copies the rows ⟨hl:f1⟩and re-mints ids."
        let result = Self.run(text.map { String($0) }, table: Self.table(["f1"]))
        #expect(result.text == "It copies the rows and re-mints ids.")
        #expect(result.cues.map(\.1) == [19])
        #expect(result.cues.first?.0 == Self.show("f1"))
    }

    @Test("3: text before a split marker is released on the first feed")
    func splitMarkerReleasesEarly() {
        var stream = CueStream(table: Self.table(["f1"]))
        stream.replyStarted()
        #expect(stream.feed("rows ⟨h") == [.text("rows ")])
        #expect(stream.feed("l:f") == [])
        #expect(stream.feed("1⟩ and") == [.cue(Self.show("f1"), offset: 5), .text("and")])
    }

    @Test("4: an unknown key is removed with no cue")
    func unknownKey() {
        let result = Self.run(["See ⟨hl:zz⟩this."], table: Self.table(["f1"]))
        #expect(result.text == "See this.")
        #expect(result.cues.isEmpty)
    }

    @Test("4b: a valid marker with no table is removed with no cue")
    func noTable() {
        let result = Self.run(["See ⟨hl:f1⟩this."], table: nil)
        #expect(result.text == "See this.")
        #expect(result.cues.isEmpty)
    }

    @Test("5: malformed bodies are removed whole, with no cue")
    func malformed() {
        // Tag-shaped near-misses (`⟨foo⟩`, `⟨f1⟩`, `⟨highlight:x⟩`) are removed whole again, as the spec says.
        for body in ["⟨hl:⟩", "⟨hl:a b⟩", "⟨foo⟩", "⟨f1⟩", "⟨highlight:x⟩", "⟨show:f2⟩"] {
            let result = Self.run(["One \(body)two."], table: Self.table(["f1", "f2", "a"]))
            #expect(result.text == "One two.", "\(body) gave \(result.text)")
            #expect(result.cues.isEmpty, "\(body)")
        }
    }

    @Test("6: an opening bracket with no close within 48 characters")
    func noCloseWithinCap() {
        let long = String(repeating: "word ", count: 12)
        let marker = Self.run(["Start ⟨hl:f1 " + long], table: Self.table(["f1"]))
        #expect(!marker.text.contains("hl:"), "a cut-short marker is dropped: \(marker.text)")
        #expect(!marker.text.contains("⟨"))
        let other = Self.run(["Start⟨ other text " + long], table: Self.table(["f1"]))
        #expect(other.text == "Start other text " + long)
        #expect(other.cues.isEmpty)
    }

    @Test("7: a marker cut off at the end is dropped, never released")
    func unterminatedAtFinish() {
        let result = Self.run(["Done. ⟨hl:f"], table: Self.table(["f1"]))
        #expect(result.text == "Done. ")
        #expect(result.cues.isEmpty)
    }

    @Test("8: CJK angle brackets and inner whitespace parse as the marker")
    func bracketVariants() {
        for marker in ["〈hl:f1〉", "⟨ hl: f1 ⟩", "<hl:f1>", "< hl:f1 >"] {
            let result = Self.run(["a \(marker)b"], table: Self.table(["f1"]))
            #expect(result.text == "a b", "\(marker) gave \(result.text)")
            #expect(result.cues.map(\.0) == [Self.show("f1")], "\(marker)")
        }
    }

    @Test("9: holds give no cue and are never spoken; ASCII <hold> counts")
    func holdOnce() {
        let result = Self.run(["Gist. ⟨hold⟩Shall I? <hold>Or not?"], table: nil)
        #expect(result.text == "Gist. Shall I? Or not?")
        #expect(result.cues.isEmpty)
    }

    @Test("10: text with no marker passes through byte-identical")
    func plainText() {
        for text in ["Plain words, nothing else.", "a < b and b > c", "use <br> here", "<b", "x <holding> y",
                     "hl: not a marker"] {
            let result = Self.run([text], table: Self.table(["f1"]))
            #expect(result.text == text, "\(text) became \(result.text)")
            #expect(result.cues.isEmpty)
        }
    }

    @Test("two show cues with nothing between them: the later one wins")
    func laterShowWins() {
        let result = Self.run(["a ⟨hl:f1⟩⟨hl:f2⟩b"], table: Self.table(["f1", "f2"]))
        #expect(result.text == "a b")
        #expect(result.cues.map(\.0) == [Self.show("f2")])
    }

    @Test("a marker with no words after it before the reply ends is dropped")
    func trailingMarker() {
        let result = Self.run(["All done. ⟨hl:f1⟩"], table: Self.table(["f1"]))
        #expect(result.text == "All done. ")
        #expect(result.cues.isEmpty)
    }

    @Test("a stray closing bracket is removed")
    func strayClose() {
        #expect(Self.run(["a ⟩b"], table: nil).text == "a b")
    }

    @Test("an ASCII marker whose key is a tool tag name is a marker, not tool markup")
    func asciiToolTagKey() {
        let result = Self.run(["Look at <hl:invoke>this part. More."], table: Self.table(["f1"]))
        #expect(result.text == "Look at this part. More.")
        #expect(result.cues.isEmpty, "invoke is never offered, so it is unknown")
    }

    // MARK: - CueMarkers.strip

    @Test("strip: whole-string cases 1, 4, 5, 7 and a marker-only reply")
    func strip() {
        #expect(CueMarkers.strip("It copies the rows ⟨hl:f1⟩and re-mints ids.") == "It copies the rows and re-mints ids.")
        #expect(CueMarkers.strip("See ⟨hl:zz⟩this.") == "See this.")
        #expect(CueMarkers.strip("One ⟨hl:a b⟩two.") == "One two.")
        #expect(CueMarkers.strip("One ⟨foo⟩two.") == "One two.")
        #expect(CueMarkers.strip("Done. ⟨hl:f") == "Done. ")
        #expect(CueMarkers.strip("⟨hl:f1⟩⟨hold⟩").isEmpty)
        #expect(CueMarkers.strip("Look <hl:invoke>here.") == "Look here.")
        #expect(CueMarkers.strip("a < b") == "a < b")
    }

    // MARK: - The LLM-side canonicalizer

    @Test("ASCII markers become canonical before the tool-markup stripper sees them")
    func canonicalizerProtectsToolMarkup() {
        var canonical = CueMarkerCanonicalizer()
        var markup = ToolMarkupStripper()
        let pieces = ["Look at <hl:inv", "oke>this part", " and <hold>this one."]
        var out = ""
        for piece in pieces { out += markup.feed(canonical.feed(piece)) }
        out += markup.feed(canonical.finish()) + markup.finish()
        #expect(out == "Look at ⟨hl:invoke⟩this part and this one.")
        #expect(!markup.sawMarkup)
    }

    @Test("the canonicalizer leaves ordinary text and real tool markup alone")
    func canonicalizerLeavesOtherText() {
        for text in ["a < b and b > c", "Sure.</function>", "<invoke name=\"x\">", "plain"] {
            var canonical = CueMarkerCanonicalizer()
            #expect(canonical.feed(text) + canonical.finish() == text, "\(text)")
        }
    }

    // MARK: - CueProcessor (tests 11–13)

    actor Recorder {
        private(set) var frames: [any Frame] = []
        func record(_ frame: any Frame) { frames.append(frame) }
        var texts: [String] { frames.compactMap { ($0 as? LLMTextFrame)?.delta } }
    }

    static func push(_ recorder: Recorder) -> Push { Push { frame, _ in await recorder.record(frame) } }

    /// Runs frames through the node; returns everything it pushed or passed.
    static func through(_ processor: CueProcessor, _ frames: [any Frame], into recorder: Recorder) async {
        for frame in frames {
            if await processor.process(frame, push: push(recorder)) == .pass { await recorder.record(frame) }
        }
    }

    @Test("11: text, cue, text, in stream order")
    func processorOrder() async throws {
        let processor = CueProcessor(trace: { _ in })
        let recorder = Recorder()
        await Self.through(processor, [CueTableFrame(table: Self.table(["f1"])), LLMResponseStartFrame(),
                                       LLMTextFrame(delta: "a ⟨hl:f1⟩b")], into: recorder)
        let frames = await recorder.frames
        try #require(frames.count == 4, "\(frames)")
        #expect(frames[0] is LLMResponseStartFrame)
        #expect((frames[1] as? LLMTextFrame)?.delta == "a ")
        #expect((frames[2] as? CueFrame)?.kind == Self.show("f1"))
        #expect((frames[2] as? CueFrame)?.offset == 2)
        #expect((frames[3] as? LLMTextFrame)?.delta == "b")
        #expect(!frames.contains { $0 is CueTableFrame }, "the table stops at the cue node")
    }

    @Test("12: no downstream text frame ever holds a bracket, however the input is split")
    func processorNeverLeaksBrackets() async {
        let reply = "First ⟨hl:f1⟩point, then 〈 hl: f2 〉second, ⟨hold⟩ok? ⟨foo⟩ ⟨hl:zz⟩ end ⟩ <hl:f1>x ⟨hl:f"
        for size in [1, 2, 3, 5, 7, 11] {
            let processor = CueProcessor(trace: { _ in })
            let recorder = Recorder()
            var frames: [any Frame] = [CueTableFrame(table: Self.table(["f1", "f2"])), LLMResponseStartFrame()]
            var rest = Substring(reply)
            while !rest.isEmpty {
                frames.append(LLMTextFrame(delta: String(rest.prefix(size))))
                rest = rest.dropFirst(size)
            }
            frames.append(LLMTextBlockEndFrame())
            frames.append(LLMResponseEndFrame(stopReason: nil))
            await Self.through(processor, frames, into: recorder)
            let texts = await recorder.texts
            #expect(!texts.contains { $0.contains("⟨") || $0.contains("⟩") || $0.contains("〈") || $0.contains("〉") },
                    "size \(size): \(texts)")
            #expect(!texts.joined().contains("hl:"), "size \(size): \(texts.joined())")
            let cues = await recorder.frames.compactMap { ($0 as? CueFrame)?.kind }
            #expect(cues == [Self.show("f1"), Self.show("f2"), Self.show("f1")], "size \(size)")
        }
    }

    @Test("13: an interruption mid-marker leaves the next reply clean")
    func interruptedMidMarker() async {
        let processor = CueProcessor(trace: { _ in })
        let recorder = Recorder()
        await Self.through(processor, [CueTableFrame(table: Self.table(["f1"])), LLMResponseStartFrame(),
                                       LLMTextFrame(delta: "Half ⟨hl:f")], into: recorder)
        await processor.interrupted(push: Self.push(recorder))
        let next = Recorder()
        await Self.through(processor, [LLMResponseStartFrame(), LLMTextFrame(delta: "1⟩ fresh reply.")], into: next)
        #expect(await next.texts.joined() == "1⟩ fresh reply.".replacingOccurrences(of: "⟩", with: ""))
        #expect(await next.frames.compactMap { $0 as? CueFrame }.isEmpty, "the table went with the interruption")
    }

    @Test("the table is for one reply: it is cleared at the reply's end")
    func tableClearedAtEnd() async {
        let processor = CueProcessor(trace: { _ in })
        let recorder = Recorder()
        await Self.through(processor, [CueTableFrame(table: Self.table(["f1"])), LLMResponseStartFrame(),
                                       LLMTextFrame(delta: "a ⟨hl:f1⟩b"), LLMResponseEndFrame(stopReason: nil),
                                       LLMResponseStartFrame(), LLMTextFrame(delta: "c ⟨hl:f1⟩d")], into: recorder)
        let cues = await recorder.frames.compactMap { $0 as? CueFrame }
        #expect(cues.count == 1)
        #expect(await recorder.texts.joined() == "a bc d")
    }
}

// S6: on a whiteboard turn the table reserves the whiteboard, so a key for something about to be drawn is a
// cue; the drawer is told the reserved ids; and the cue node tells the canvas when a reply opens and on a
// barge-in.
extension CueMarkerTests {

    static let sketch = "island-sketch"
    static let reserving = CueTable(
        rows: [CueTable.Row(key: "c", address: Address(surface: sketch, part: "c"), label: "node \"C\"")],
        surface: .whiteboard, reservedSurface: sketch)

    @Test("a reserving table turns an unknown key into a cue on the whiteboard; a tag name is still dropped")
    func reservedKeyIsACue() {
        let result = Self.run(["Requests wait in ⟨hl:queue⟩the queue, ⟨hl:invoke⟩then run."], table: Self.reserving)
        #expect(result.text == "Requests wait in the queue, then run.")
        #expect(result.cues.map(\.0) == [.show(Address(surface: Self.sketch, part: "queue"))])

        let plain = CueTable(rows: Self.reserving.rows, surface: .whiteboard)
        #expect(Self.run(["In ⟨hl:queue⟩the queue."], table: plain).cues.isEmpty,
                "a table that does not reserve drops an unknown key")
    }

    @Test("reserved parts: keys not in a row, each with up to six words after it")
    func reservedParts() {
        let spoken = "First ⟨hl:c⟩C runs, then ⟨hl:queue⟩the queue holds every request until a worker "
            + "frees up, and ⟨hl:worker⟩a worker ⟨hl:invoke⟩takes it."
        #expect(ReservedCue.extract(from: spoken, table: Self.reserving) == [
            ReservedPart(id: "queue", words: "the queue holds every request until"),
            ReservedPart(id: "worker", words: "a worker"),
        ])
        #expect(ReservedCue.extract(from: spoken, table: CueTable(rows: Self.reserving.rows, surface: .whiteboard))
            .isEmpty, "nothing is reserved without a reserving table")
        #expect(ReservedCue.extract(from: spoken, table: nil).isEmpty)
    }

    final class Resets: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [CueReset] = []
        func add(_ reset: CueReset) { lock.lock(); rows.append(reset); lock.unlock() }
        var all: [CueReset] { lock.lock(); defer { lock.unlock() }; return rows }
    }

    @Test("the cue node tells the canvas once when a reply opens, and on a barge-in")
    func cueNodeResets() async {
        let resets = Resets()
        let processor = CueProcessor(resetCues: { resets.add($0) }, trace: { _ in })
        let recorder = Recorder()
        await Self.through(processor, [CueTableFrame(table: Self.reserving), LLMResponseStartFrame(),
                                       LLMTextFrame(delta: "a "), LLMResponseStartFrame(),
                                       LLMTextFrame(delta: "b"), LLMResponseEndFrame(stopReason: nil)],
                           into: recorder)
        #expect(resets.all == [.replyOpened], "a second start inside one reply is the same reply")
        await Self.through(processor, [LLMResponseStartFrame()], into: recorder)
        #expect(resets.all == [.replyOpened, .replyOpened])
        await processor.interrupted(push: Self.push(recorder))
        #expect(resets.all == [.replyOpened, .replyOpened, .bargeIn])
        await Self.through(processor, [LLMResponseStartFrame()], into: recorder)
        #expect(resets.all.last == .replyOpened, "the reply after a barge-in opens fresh")
    }

    @Test("S6 fix: the conversation's end clears the glows; every other interruption is a barge-in")
    func interruptionReasons() async {
        let resets = Resets()
        let processor = CueProcessor(resetCues: { resets.add($0) }, trace: { _ in })
        let recorder = Recorder()
        for reason in [InterruptionReason.bargeIn, .replyCut, .superseded, .stopped] {
            await processor.interrupted(reason: reason, push: Self.push(recorder))
        }
        #expect(resets.all == [.bargeIn, .bargeIn, .bargeIn, .conversationEnded])
    }

    @Test("S6 fix: a late act's second start in the same user turn does not reset; the next turn does")
    func resetFollowsTheUserTurn() async {
        let resets = Resets()
        let processor = CueProcessor(resetCues: { resets.add($0) }, trace: { _ in })
        let recorder = Recorder()
        let turn = UUID(), next = UUID()
        await Self.through(processor, [LLMResponseStartFrame(turnID: turn), LLMTextFrame(delta: "a"),
                                       LLMResponseEndFrame(stopReason: nil),
                                       LLMResponseStartFrame(turnID: turn), LLMTextFrame(delta: "b"),
                                       LLMResponseEndFrame(stopReason: nil)], into: recorder)
        #expect(resets.all == [.replyOpened], "the late act is the same user turn")
        await Self.through(processor, [LLMResponseStartFrame(turnID: next)], into: recorder)
        #expect(resets.all == [.replyOpened, .replyOpened])
        await Self.through(processor, [LLMResponseEndFrame(stopReason: nil), LLMResponseStartFrame()],
                           into: recorder)
        #expect(resets.all == [.replyOpened, .replyOpened, .replyOpened],
                "a start with no turn opens a reply as before")
    }
}
