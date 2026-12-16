import Foundation
import Testing
@testable import Base
@testable import Decide
@testable import TestSupport

/// Since the gate is a drawing period that ends the person's wait (default 10 s) after the last edit or
/// speech; it holds while the person talks or a reply plays, answers a period once and drops a period of
/// cosmetic edits.
@Suite("Whiteboard edits: the response (VOI-231 T6)")
struct EditResponseTests {

    static let sketch = "sketch-1"
    static func address(_ part: String) -> Address { Address(surface: sketch, part: part) }
    static let t0 = Date(timeIntervalSince1970: 1_000_000)

    static func edit(_ part: String, _ kind: Decide.ChangeKind, _ words: String) -> Decide.BoardEdit {
        Decide.BoardEdit(address: address(part), kind: kind, words: words)
    }

    static let addedAF = edit("user-af", .added(.edge), "added an arrow from A to F")
    static let nudge = edit("c", .moved(small: true), "moved node \"C\"")
    static let recolour = edit("f", .restyled, "changed the colour of node \"F\"")

    // MARK: - The gate

    @Test("a cosmetic-only batch is dropped, with nothing to say")
    func cosmeticBatchIsSilent() {
        var gate = EditResponseGate()
        gate.record([Self.nudge, Self.recolour], at: Self.t0)
        #expect(gate.poll(at: Self.t0.addingTimeInterval(10.1)) == .dropped([Self.nudge, Self.recolour]))
        #expect(gate.poll(at: Self.t0.addingTimeInterval(15)) == .nothing)
    }

    @Test("a meaning-changing period answers once, the wait after the last edit and not before")
    func meaningBatchFiresOnceAfterQuiet() {
        var gate = EditResponseGate()
        gate.record([Self.addedAF], at: Self.t0)
        #expect(gate.poll(at: Self.t0.addingTimeInterval(1)) == .waiting(until: Self.t0.addingTimeInterval(10)))
        // Drawing goes on: the quiet window starts again from the last edit.
        let deleted = Self.edit("c", .deleted(.node), "deleted node \"C\"")
        gate.record([Self.nudge, deleted], at: Self.t0.addingTimeInterval(1.5))
        #expect(gate.poll(at: Self.t0.addingTimeInterval(2.5)) == .waiting(until: Self.t0.addingTimeInterval(11.5)))
        guard case let .respond(response) = gate.poll(at: Self.t0.addingTimeInterval(11.6)) else {
            Issue.record("no response after the quiet window")
            return
        }
        #expect(response.edits == [deleted, Self.addedAF], "the most meaningful change first, cosmetic left out")
        #expect(response.primary == deleted)
        #expect(response.words == "The person deleted node \"C\", and added an arrow from A to F on the whiteboard.")
        #expect(gate.poll(at: Self.t0.addingTimeInterval(20)) == .nothing, "one response for the period")
    }

    @Test("held while the person talks or a reply plays; answered after the turn ends")
    func heldWhileTalking() {
        var gate = EditResponseGate()
        gate.talking(true, at: Self.t0)
        gate.record([Self.addedAF], at: Self.t0.addingTimeInterval(0.5))
        #expect(gate.poll(at: Self.t0.addingTimeInterval(3)) == .held)
        #expect(gate.poll(at: Self.t0.addingTimeInterval(6)) == .held)
        gate.talking(false, at: Self.t0.addingTimeInterval(7))
        #expect(gate.poll(at: Self.t0.addingTimeInterval(7.2))
            == .waiting(until: Self.t0.addingTimeInterval(7 + gate.wait)))
        guard case let .respond(response) = gate.poll(at: Self.t0.addingTimeInterval(7 + gate.wait + 0.1)) else {
            Issue.record("no response after the turn ended")
            return
        }
        #expect(response.primary == Self.addedAF)
    }

    @Test("an edit added then deleted in the same batch says nothing")
    func addedThenDeletedCancels() {
        var gate = EditResponseGate()
        gate.record([Self.addedAF], at: Self.t0)
        gate.record([Self.edit("user-af", .deleted(.edge), "deleted the arrow from A to F")],
                    at: Self.t0.addingTimeInterval(0.5))
        #expect(gate.poll(at: Self.t0.addingTimeInterval(11)) == .dropped([]))
    }

    // MARK: - The plan

    static let bfsRoot = Address(surface: sketch, part: "p-bfs")
    static func bfsBoard(notes: [Address: String] = [:]) -> Decide.BoardState {
        var walks = WalkStacks()
        walks.push(Walk(root: bfsRoot, steps: [address("a"), address("b"), address("c")],
                        label: "breadth-first search from A"), for: .localPerson)
        var board = Decide.BoardState(walks: walks)
        board.editNotes = notes
        return board
    }

    static func plan(_ kind: Decide.ChangeKind, at part: String, board: Decide.BoardState,
                     urgency: Urgency = .waitForPause) -> Decide.TurnPlan {
        Decide.plan(.event(.change(address(part), by: .localPerson, kind, urgency)), board, .shipped,
                    channels: .shipped)
    }

    @Test("BFS: the added edge A→F is one voice line naming it, a restart-walk offer, and the edge shown")
    func bfsAddedEdge() throws {
        let board = Self.bfsBoard(notes: [Self.address("user-af"):
            "The person added an arrow from A to F on the whiteboard."])
        let plan = Self.plan(.added(.edge), at: "user-af", board: board)

        #expect(plan.source == .event)
        #expect(plan.pieces.map(\.content) == [.voice])
        #expect(plan.pieces.first?.urgency == .waitForPause)
        #expect(plan.voiceBudget == .gistAndNudge)
        #expect(plan.offer?.kind == .restartWalk(root: Self.bfsRoot))
        #expect(plan.actions == [.show(Self.address("user-af"))])
        let context = try #require(plan.eventContext)
        #expect(context.contains("added an arrow from A to F"))
        #expect(context.contains("breadth-first search from A"))
        #expect(context.contains("run the walk again"))
    }

    @Test("no walk: the context names what was built from the drawing")
    func nonWalkBoardWithDependent() throws {
        var board = Decide.BoardState(subjectIsland: "I-cache",
                                      places: [.init(key: "I-cache", address: Address(surface: "I-cache"),
                                                     label: "the request flow notes", kind: .island)])
        board.editNotes = [Self.address("cache"): "The person deleted node \"Cache\" on the whiteboard."]
        let plan = Self.plan(.deleted(.node), at: "cache", board: board)

        #expect(plan.offer == nil)
        #expect(plan.actions.isEmpty, "a deleted element cannot be shown")
        let context = try #require(plan.eventContext)
        #expect(context.contains("deleted node \"Cache\""))
        #expect(context.contains("The request flow notes was built from this drawing."))
    }

    @Test("no walk and nothing built from it: the context asks the model to relate the drawing")
    func nonWalkBoardAlone() throws {
        let plan = Self.plan(.movedIntoGroup, at: "d", board: .empty)
        let context = try #require(plan.eventContext)
        #expect(context.contains("Connect the drawing to the conversation so far."))
        #expect(plan.actions == [.show(Self.address("d"))])
    }

    // MARK: - Talk off

    /// Since it never reads the edit back: only a board with a walk gets one.
    @Test("T5b: the fixed line for Talk off offers the walk again, and is silent otherwise")
    func fixedLineForTalkOff() {
        let bfs = Self.plan(.added(.edge), at: "user-af", board: Self.bfsBoard(notes: [Self.address("user-af"):
            "The person added an arrow from A to F on the whiteboard."]))
        #expect(bfs.eventFallbackLine == "The drawing may change what the walk showed. Should I run it again?")

        var board = Decide.BoardState(subjectIsland: "I-cache",
                                      places: [.init(key: "I-cache", address: Address(surface: "I-cache"),
                                                     label: "the request flow notes", kind: .island)])
        board.editNotes = [Self.address("cache"): "The person deleted node \"Cache\" on the whiteboard."]
        let dependent = Self.plan(.deleted(.node), at: "cache", board: board)
        #expect(dependent.eventFallbackLine == nil)

        let alone = Self.plan(.movedIntoGroup, at: "d", board: .empty)
        #expect(alone.eventFallbackLine == nil)

        let cosmetic = Self.plan(.moved(small: false), at: "c", board: Self.bfsBoard())
        #expect(cosmetic.eventFallbackLine == nil)
    }

    @Test("a cosmetic change, or an edit set to show only, says nothing")
    func cosmeticAndShowOnly() {
        let moved = Self.plan(.moved(small: false), at: "c", board: Self.bfsBoard())
        #expect(moved.intent == .noise)
        #expect(moved.pieces.isEmpty)
        let quiet = Self.plan(.added(.edge), at: "user-af", board: Self.bfsBoard(), urgency: .showOnly)
        #expect(quiet.pieces.isEmpty)
        #expect(quiet.actions == [.show(Self.address("user-af"))])
    }

    // MARK: - The voice model

    @Test("the event's voice piece reaches the voice model with its context; the restart offer is held")
    func eventVoiceReachesTheModel() async throws {
        let board = Self.bfsBoard(notes: [Self.address("user-af"):
            "The person added an arrow from A to F on the whiteboard."])
        let plan = Self.plan(.added(.edge), at: "user-af", board: board)
        let staging = DecideWiringTests.FakeStaging()
        let sender = DecideWiringTests.sender("The shortest path to F is one step now. Should I run the search again?")
        let rig = await DecideWiringTests.rig(sender: sender, router: DecideWiringTests.JevRouter([]),
                                              board: board, staging: staging)

        await rig.pipeline.push(EventVoiceFrame(plan: plan))
        _ = await waitUntil(5) { await DecideWiringTests.ends(rig) > 0 }
        await rig.pipeline.settle()

        let system = try BoardEvidenceTests.systemText(try #require(sender.requests.first))
        #expect(system.contains("added an arrow from A to F"))
        #expect(system.contains("run the walk again"))
        let frames = await rig.pipeline.frames(at: 1)
        #expect(DecideWiringTests.spoken(frames).contains("Should I run the search again?"))
        #expect(await staging.plans.first?.actions == [.show(Self.address("user-af"))])
        #expect(rig.trace.contains("offer held kind=restart_walk"))
    }
}
