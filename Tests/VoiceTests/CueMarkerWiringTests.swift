import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import CanvasAssembly
@testable import Compose
@testable import TestSupport

// S2 (P4): the cue rules and the id table ride below the cache boundary on a respond turn that has an island
// to point at, and the markers never reach the voice model's own copies of its reply.
struct CueMarkerWiringTests {

    static let table = CueTable.island("answer-1", document: """
    root = Card([f1, f2])
    f1 = Callout("info", "The guard drops image turns", "Body.")
    f2 = Callout("warning", "Retry has no cap", "More.")
    """)

    static func rig(sender: any VoiceStreaming, size: Double,
                    table: CueTable?) async throws -> ScriptedPipeline {
        let router = try TurnProgramWiringTests.router(TurnProgramWiringTests.answers(kind: "respond", size: size))
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { TurnProgramWiringTests.turnContext() }, router: router,
                               cueTable: { _, _ in table }, trace: { _ in })
        return await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
    }

    @Test("the cue rules and table are sent below the cache boundary, after the plan line")
    func promptCarriesTable() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["The guard drops images."])])
        let rig = try await Self.rig(sender: sender, size: 0, table: Self.table)
        let frames = await TurnProgramWiringTests.run("why are images dropped?", rig: rig)

        let system = try BoardEvidenceTests.systemText(try #require(sender.requests.first))
        let block = try #require(system.range(of: Self.table.promptBlock), "table missing: \(system)")
        let plan = try #require(system.range(of: ReplyProcessor.instructionsHeader))
        let stable = TurnProgramWiringTests.turnContext().cacheablePrefixLength
        #expect(system.distance(from: system.startIndex, to: block.lowerBound) > stable)
        #expect(plan.lowerBound < block.lowerBound)
        #expect(system.contains("- f1: Callout \"The guard drops image turns\""))

        let table = frames.firstIndex { $0 is CueTableFrame }
        let text = frames.firstIndex { $0 is LLMTextFrame }
        #expect(table != nil && text != nil)
        if let table, let text { #expect(table < text, "the table goes ahead of the reply's text") }
        #expect((frames.first { $0 is CueTableFrame } as? CueTableFrame)?.table == Self.table)
    }

    @Test("no island to point at: no rules, no table")
    func noTableNoRules() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["Fine."])])
        let rig = try await Self.rig(sender: sender, size: 0, table: nil)
        _ = await TurnProgramWiringTests.run("hello", rig: rig)
        let system = try BoardEvidenceTests.systemText(try #require(sender.requests.first))
        #expect(!system.contains("⟨hl:"))
        #expect(!system.contains("⟨hold⟩"), "a speech-only turn has no hold")
    }

    @Test("an island turn asks for ⟨hold⟩ before its closing question")
    func islandTurnAsksForHold() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["Two places change."])])
        let rig = try await Self.rig(sender: sender, size: 3, table: nil)
        _ = await TurnProgramWiringTests.run("what do we need for images?", rig: rig)
        let system = try BoardEvidenceTests.systemText(try #require(sender.requests.first))
        #expect(system.contains(ReplyProcessor.islandPlanLines(first: ReplyProcessor.firstSentenceLine)
                                + "\n" + ReplyProcessor.holdLine))
    }

    @Test("an ASCII marker naming a tool tag reaches the cue node as a marker, and nothing is swallowed")
    func asciiToolTagMarker() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["Look at <hl:inv", "oke>this part."])])
        let rig = try await Self.rig(sender: sender, size: 0, table: Self.table)
        let frames = await TurnProgramWiringTests.run("show me", rig: rig)
        // The shaper ends a sentence with a space; only the words matter here.
        let spoken = TurnProgramWiringTests.spoken(frames).trimmingCharacters(in: .whitespaces)
        #expect(spoken == "Look at ⟨hl:invoke⟩this part.", "got \(spoken)")
        #expect(sender.requests.count == 1, "no markup retry")
    }

    @Test("the island's author gets the reply and gist without markers")
    func authorReplyIsClean() async throws {
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(
            ["The guard ⟨hl:f1⟩drops image turns, and ", "<hl:f2>retry has no cap. ⟨hold⟩Want the fix?"])])
        let rig = try await Self.rig(sender: sender, size: 3, table: Self.table)
        let frames = await TurnProgramWiringTests.run("what is wrong with images?", rig: rig)
        let shown = try #require(TurnProgramWiringTests.presentations(frames).first)
        #expect(shown.spokenReply == "The guard drops image turns, and retry has no cap. Want the fix?")
        #expect(!shown.spokenGist.contains("⟨"), "gist: \(shown.spokenGist)")
        #expect(!shown.spokenGist.contains("hl:"), "gist: \(shown.spokenGist)")
    }

    final class Flags: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [Bool] = []
        func add(_ flag: Bool) { lock.lock(); rows.append(flag); lock.unlock() }
        var all: [Bool] { lock.lock(); defer { lock.unlock() }; return rows }
    }

    @Test("S6: a whiteboard turn asks for the whiteboard table, and the drawer gets the reserved ids")
    func whiteboardTurnReserves() async throws {
        let sketch = "island-sketch"
        let table = CueTable(rows: [CueTable.Row(key: "c", address: Address(surface: sketch, part: "c"),
                                                 label: "node \"C\"")],
                             surface: .whiteboard, reservedSurface: sketch)
        let flags = Flags()
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(
            ["Requests wait in ⟨hl:queue⟩the queue after ⟨hl:c⟩C."])])
        let router = try TurnProgramWiringTests.router(
            TurnProgramWiringTests.answers(kind: "respond", named: "whiteboard", size: 2))
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { TurnProgramWiringTests.turnContext() }, router: router,
                               cueTable: { _, whiteboard in flags.add(whiteboard); return table }, trace: { _ in })
        let rig = await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
        let frames = await TurnProgramWiringTests.run("draw how requests flow", rig: rig)

        #expect(flags.all == [true])
        let shown = try #require(TurnProgramWiringTests.presentations(frames).first)
        #expect(shown.place == .whiteboardNamed)
        #expect(shown.reservedParts == [ReservedPart(id: "queue", words: "the queue after")],
                "c is a row, so only queue is reserved")
        #expect(!shown.spokenGist.contains("hl:"))
        let starts = frames.compactMap { $0 as? LLMResponseStartFrame }
        #expect(!starts.isEmpty)
        #expect(starts.allSatisfy { $0.turnID == shown.operationID },
                "every reply start names the user turn: \(starts.map(\.turnID))")
    }

    @Test("S6: a turn that is not a whiteboard turn asks for the table with false")
    func plainTurnIsNotWhiteboard() async throws {
        let flags = Flags()
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream(["Fine."])])
        let router = try TurnProgramWiringTests.router(TurnProgramWiringTests.answers(kind: "respond", size: 0))
        let llm = VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                               context: { TurnProgramWiringTests.turnContext() }, router: router,
                               cueTable: { _, whiteboard in flags.add(whiteboard); return nil }, trace: { _ in })
        let rig = await ScriptedPipeline.make([llm, PassThroughProcessor()], names: ["llm", "tail"])
        _ = await TurnProgramWiringTests.run("hello", rig: rig)
        #expect(flags.all == [false])
    }
}
