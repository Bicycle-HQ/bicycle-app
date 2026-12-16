import Foundation
import Base
import VoiceTurn

extension Decide {
    /// A meaning-changing edit gets one line and one question from the voice, with the element
    /// shown; a cosmetic edit says nothing. The reply relates the drawing to the conversation and
    /// never reads the edit back.
    static func changePlan(_ address: Address, by actor: Patch.Actor, _ kind: ChangeKind, _ urgency: Urgency,
                           board: BoardState, channels: ChannelRegistry) -> TurnPlan {
        guard kind.isMeaningChanging else {
            return TurnPlan(intent: .noise, pieces: [], placement: .none, voiceBudget: .none, grounding: .covered,
                            source: .event, version: 1, actor: .localPerson)
        }
        // A deleted element is no longer on the board to show.
        let actions: [Action]
        if case .deleted = kind { actions = [] } else { actions = [.show(address)] }
        guard urgency != .showOnly else {
            var shown = TurnPlan(intent: .answer, pieces: [], placement: .none, voiceBudget: .none, actions: actions,
                                 grounding: .covered, source: .event, version: 1, actor: actor)
            shown.showsInPlace = true
            return shown
        }
        let walk = changedWalk(on: address.surface, board: board)
        var plan = TurnPlan(
            intent: .answer,
            pieces: [Piece(id: Piece.id("edit", address), channel: eventVoiceChannel(channels), content: .voice,
                           target: address, urgency: urgency)],
            placement: .none, voiceBudget: .gistAndNudge,
            offer: walk.map { Offer(asked: "", kind: .restartWalk(root: $0.root), afterEdit: true) },
            actions: actions, grounding: .covered, source: .event, version: 1, actor: actor)
        // The element is lit where it is; the view moves only when it is off screen.
        plan.showsInPlace = true
        plan.eventContext = changeContext(address, kind, walk: walk, board: board)
        plan.eventFallbackLine = changeFallbackLine(address, kind, walk: walk, board: board)
        return plan
    }

    /// Said when no voice model is live. Never reads the edit back: offers to rerun a walk over the drawing, else `nil`.
    static func changeFallbackLine(_ address: Address, _ kind: ChangeKind, walk: Walk?,
                                   board: BoardState) -> String? {
        walk == nil ? nil : "The drawing may change what the walk showed. Should I run it again?"
    }

    /// The newest walk over the whiteboard the change is on: its root or a
    /// step is on that surface.
    static func changedWalk(on surface: SurfaceID, board: BoardState) -> Walk? {
        board.walks.walks(for: .localPerson).last { walk in
            walk.root.surface == surface || walk.steps.contains { $0.surface == surface }
        }
    }

    /// The final drawing and the person's words in the period, with the rules for relating them to
    /// the conversation.
    static func changeContext(_ address: Address, _ kind: ChangeKind, walk: Walk?, board: BoardState) -> String {
        let what = board.editNotes[address] ?? "The person \(kind.plainWords) on the whiteboard."
        var lines = ["The person drew on the whiteboard and has stopped. The changed parts of the drawing, "
                     + "each as it is now: " + what]
        if !board.drawingWords.isEmpty {
            lines.append("While drawing, the person said, in this order: "
                         + board.drawingWords.map { "\"\($0)\"" }.joined(separator: "; ") + ".")
        }
        if let dependent = dependent(of: address.surface, board: board) {
            lines.append("\(dependent.capitalisedFirst) was built from this drawing.")
        }
        lines.append("Connect the drawing to the conversation so far. In one or two plain sentences, relate it "
                     + "to what is being discussed: what it adds, changes or contradicts, or one question it raises.")
        if let walk {
            lines.append("The whiteboard has a step-by-step walk over this drawing: \"\(walk.label)\". If the "
                         + "drawing changes what that walk shows, such as a path or result it found, say so and "
                         + "ask one question: whether to run the walk again.")
        }
        lines.append("Do not list or read back the changes, and do not describe the rest of the board.")
        lines.append("Do not mention the view, the camera, scrolling or highlighting.")
        lines.append("If you have nothing useful to add, reply with no text at all.")
        return lines.joined(separator: "\n")
    }

    /// The island the last voice turn made, by its label; `nil` when none or it is the whiteboard.
    static func dependent(of surface: SurfaceID, board: BoardState) -> String? {
        guard let island = board.subjectIsland, island != surface,
              let place = board.place(at: Address(surface: island)) else { return nil }
        return place.label
    }
}

extension Decide.ChangeKind {
    /// The change without its element's name, for an event with no words
    /// recorded: "added an arrow".
    var plainWords: String {
        switch self {
        case .added(.edge): "added an arrow"
        case .added(.node): "added a box"
        case .deleted(.edge): "deleted an arrow"
        case .deleted(.node): "deleted a box"
        case .movedIntoGroup: "moved a box into a group"
        case .movedOutOfGroup: "moved a box out of its group"
        case .moved: "moved a box"
        case .resized: "resized a box"
        case .restyled: "changed a colour"
        case .renamed: "renamed a label"
        case .rewired: "changed where an arrow goes"
        }
    }
}

private extension String {
    var capitalisedFirst: String { prefix(1).uppercased() + dropFirst() }
}
