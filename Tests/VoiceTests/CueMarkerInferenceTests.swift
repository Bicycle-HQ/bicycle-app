import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import CanvasAssembly
@testable import TestSupport

// When a reply has no model-written show marker, the cue stage puts a show cue where the spoken words name a
// row's label: the label's quoted text or a distinctive two-word phrase from it, first mention only, at most
// one cue per sentence, never for root.
struct CueMarkerInferenceTests {

    static let island = "answer-1"
    static let table = CueTable(rows: [
        CueTable.Row(key: "root", address: Address(surface: island), label: "the whole island"),
        CueTable.Row(key: "voice", address: Address(surface: island, part: "voice"),
                     label: "Callout \"The voice path\""),
        CueTable.Row(key: "router", address: Address(surface: island, part: "router"),
                     label: "Callout \"The router decides what happens\""),
        CueTable.Row(key: "outline", address: Address(surface: island, part: "outline"), label: "Card"),
    ])
    static func show(_ key: String) -> CueFrame.Kind { .show(Address(surface: island, part: key)) }

    static func run(_ pieces: [String], table: CueTable? = table)
        -> (text: String, cues: [(CueFrame.Kind, Int)], order: [String], traces: [String]) {
        var stream = CueStream(table: table)
        stream.replyStarted()
        var outputs: [CueStream.Output] = []
        for piece in pieces { outputs += stream.feed(piece) }
        outputs += stream.replyEnded()
        var text = ""
        var cues: [(CueFrame.Kind, Int)] = []
        var order: [String] = []
        for output in outputs {
            switch output {
            case let .text(value): text += value; order.append(value)
            case let .cue(kind, offset): cues.append((kind, offset)); order.append("⟨cue⟩")
            }
        }
        return (text, cues, order, stream.takeDrops())
    }

    @Test("a label phrase in the reply gets a show cue at its offset, ahead of its words")
    func labelPhraseInfersCue() throws {
        let reply = "Sure. The voice path comes first, and the router decides what happens next. "
            + "Then the router decides again. The voice path is where it starts."
        // Split inside both phrases: the stage must hold a possible phrase start.
        let pieces = ["Sure. The voi", "ce path comes first, and the router dec",
                      "ides what happens next. Then the rou", "ter decides again. The voice path is where it starts."]
        let result = Self.run(pieces)
        #expect(result.text == reply, "no words lost or moved")
        #expect(result.cues.count == 2, "got \(result.cues)")
        let voiceOffset = reply.distance(from: reply.startIndex, to: try #require(reply.range(of: "The voice"))
            .lowerBound)
        let routerOffset = reply.distance(from: reply.startIndex,
                                          to: try #require(reply.range(of: "router decides again")).lowerBound)
        #expect(result.cues.first?.0 == Self.show("voice"))
        #expect(result.cues.first?.1 == voiceOffset)
        // One cue per sentence: the router in the first sentence waits; the second sentence takes it, on its
        // distinctive two-word phrase.
        #expect(result.cues.last?.0 == Self.show("router"))
        #expect(result.cues.last?.1 == routerOffset)
        // In stream order: the cue goes out right before the words it cues.
        let cueIndex = try #require(result.order.firstIndex(of: "⟨cue⟩"))
        #expect(result.order[cueIndex + 1].hasPrefix("The voice"), "order: \(result.order)")
        #expect(result.traces.contains("cue inferred key=voice phrase=The voice path"), "\(result.traces)")
        #expect(result.traces.contains("cue inferred key=router phrase=router decides"), "\(result.traces)")
    }

    @Test("a reply with a model-written show marker gets no inferred cues")
    func modelMarkerSuppressesInference() {
        let result = Self.run(["⟨hl:router⟩The router decides what happens. The voice path is next."])
        #expect(result.text == "The router decides what happens. The voice path is next.")
        #expect(result.cues.count == 1, "got \(result.cues)")
        #expect(result.cues.first?.0 == Self.show("router"))
        #expect(!result.traces.contains { $0.hasPrefix("cue inferred") })
    }

    @Test("no label named, root's label, or no table: no inferred cue")
    func noMatchNoCue() {
        #expect(Self.run(["Nothing here names a block. Look at the whole island."]).cues.isEmpty)
        #expect(Self.run(["The voice path is where it starts."], table: nil).cues.isEmpty)
        // A word that only starts like a phrase word is not a match.
        #expect(Self.run(["The voice pathway is new."]).cues.isEmpty)
    }

    // Review fixes on the inference fallback (fix3).

    static func row(_ key: String, _ label: String, surface: String = island) -> CueTable.Row {
        CueTable.Row(key: key, address: Address(surface: surface, part: key), label: label)
    }

    @Test("a shorter phrase waits while a longer one starting at the same word may still arrive")
    func longerPhraseWins() {
        let table = CueTable(rows: [Self.row("v", "Callout \"Voice\""), Self.row("va", "Callout \"Voice agent\"")])
        let result = Self.run([" The", " voice", " agent", " hands"], table: table)
        #expect(result.text == " The voice agent hands")
        #expect(result.cues.count == 1, "got \(result.cues)")
        #expect(result.cues.first?.0 == Self.show("va"), "got \(result.cues)")
    }

    @Test("common words do not become cues")
    func commonWordsAreNotCues() {
        let board = "sketch-1"
        // A node named with one word, on the whiteboard: never a cue.
        let node = CueTable(rows: [Self.row("n1", "node \"Agent\"", surface: board)], surface: .whiteboard)
        #expect(Self.run(["the agent you dispatched is done."], table: node).cues.isEmpty)
        // An arrow without its own label names its ends, not itself.
        let arrow = CueTable(rows: [Self.row("e1", "arrow \"Voice → Agent:\"", surface: board)],
                             surface: .whiteboard)
        #expect(Self.run(["The voice agent replies."], table: arrow).cues.isEmpty)
        // A phrase two rows claim names neither.
        let shared = CueTable(rows: [Self.row("a", "Callout \"Voice agent\""), Self.row("b", "Card \"Voice agent\"")])
        #expect(Self.run(["The voice agent replies."], table: shared).cues.isEmpty)
        // A two-word label with a stopword is not a phrase.
        let weak = CueTable(rows: [Self.row("a", "Callout \"The agent\"")])
        #expect(Self.run(["Then the agent replies."], table: weak).cues.isEmpty)
        // A one-word variant literal is never inferred from.
        let variant = CueTable(rows: [Self.row("a", "Callout \"warning\"")])
        #expect(Self.run(["That is a warning sign."], table: variant).cues.isEmpty)
        // A trailing token with no letters holds nothing back.
        var stream = CueStream(table: Self.table)
        stream.replyStarted()
        let out = stream.feed("Look here —")
        #expect(out.contains { if case .text("Look here —") = $0 { true } else { false } }, "got \(out)")
    }

    @Test("an island block's title literal is its label, not its variant")
    func titleLiteralOverVariant() {
        #expect(CueTable.label(ofStatement: "c = Callout(\"warning\", \"Latency\")") == "Callout \"Latency\"")
    }

    @Test("the cue rules and table are traced once per turn with their size")
    func promptIsTraced() async throws {
        let trace = TraceLog()
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["The guard drops images."])])
        let router = try TurnProgramWiringTests.router(TurnProgramWiringTests.answers(kind: "respond", size: 0))
        let table = CueMarkerWiringTests.table
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { TurnProgramWiringTests.turnContext() }, router: router,
                               cueTable: { _, _ in table }, trace: { trace.accept($0) })
        let rig = await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
        _ = await TurnProgramWiringTests.run("why are images dropped?", rig: rig)
        let lines = trace.lines.filter { $0.hasPrefix("cue prompt ") }
        #expect(lines == ["cue prompt rows=\(table.rows.count) bytes=\(table.promptBlock.utf8.count)"],
                "got \(lines)")
    }
}
