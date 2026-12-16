import Foundation
import Base

// The deep run's map walk on the sketch (`Walk.deepSketchPart`), started by its button or by asking. It says its own steps, so the voice says nothing.

extension Decide.TurnRules {

    var deepSketchWalk: Walk? {
        board.walks.walks(for: person).last { $0.root.part == Walk.deepSketchPart }
    }

    /// The sketch's "Walk me through this" button: always the walk.
    func deepSketchWalkClick() -> Decide.TurnPlan? {
        guard turn.source == .click, turn.text == Walk.deepSketchClickText else { return nil }
        return deepSketchWalkPlan(by: "click")
    }

    /// From step 1, or resumed after a question. A turn naming another place keeps the other walk rules.
    func deepSketchWalkPlan(by: String, named: Address? = nil) -> Decide.TurnPlan? {
        guard let walk = deepSketchWalk, !walk.steps.isEmpty else { return nil }
        if let named, named.surface != walk.root.surface
            || named.part.map({ part in !walk.steps.contains { $0.part == part } }) == true {
            return nil
        }
        let resumes = walk.state == .paused
        let control: Decide.WalkControl = resumes ? .resume : .goto(0)
        let index = resumes ? (walk.pausedAt ?? walk.cursor ?? -1) + 1 : 0
        let first = walk.steps.indices.contains(index) ? walk.steps[index] : walk.steps[0]
        var made = plan(.control(control, root: walk.root), pieces: [], budget: .none, actions: [.show(first)])
        made.planNotes.append("[canvas island-plan] deep sketch walk by=\(by) control=\(resumes ? "resume" : "start")"
                              + " steps=\(walk.steps.count) root=\(walk.root.traceName)")
        return made
    }
}
