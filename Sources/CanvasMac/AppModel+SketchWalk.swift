import Base
import Compose
import Foundation
import Stage

// A deep fill's map is a walk on the board's walk player, like any whiteboard walk. It plays when the map lands in a live conversation; otherwise the click starts it through Decide.

extension AppModel {

    /// The voice says this in its own words when a walk landed while a question held the floor.
    static let landedWalkContext = "Walk: the step-by-step walk of the drawing on the whiteboard is ready. It did"
        + " not start, because the person asked something while it was being drawn, and it waits before its first"
        + " step. Ask the person, in one short question, whether to start the walk now. Do not describe its steps."

    func adoptSketchWalk(_ walk: [SketchFieldDrawer.WalkStep], boardID: UUID) async {
        guard let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        let sketch = coordinator.sketchIslandID
        let registry = canvasRegistry
        let steps = walk.compactMap { step -> WalkStepPlayback? in
            guard let first = step.ids.first else { return nil }
            let ids = step.ids
            return WalkStepPlayback(address: Address(surface: sketch, part: first), narration: step.narration,
                                    apply: { [weak self] in
                await MainActor.run {
                    self?.sketchWalkWaiting[boardID] = nil
                    guard let coordinator = registry.coordinator(for: boardID),
                          ids.contains(where: { coordinator.document[$0] != nil }) else { return false }
                    coordinator.lightSketch(ids)
                    return true
                }
            })
        }
        guard !steps.isEmpty else { return }
        let root = Address(surface: sketch, part: Walk.deepSketchPart)
        let player = stagingFactory.walkPlayer(for: boardID)
        // A deep run's map lands late; a walk playing now keeps the player, and this one waits for the click.
        let walkPlaying = await player.isPlaying()
        let live = voice.presence(for: boardID) == .callOnBoard && !walkPlaying
        if walkPlaying {
            Trace.line("sketch walk waits board=\(boardID.uuidString.prefix(8)) reason=a walk is playing")
        }
        await player.adopt(
            Walk(root: root, steps: steps.map(\.address), label: "the map", autoplay: live),
            steps: steps, reset: { true }, autoplay: live, startOver: false)
        sketchWalkWaiting[boardID] = live ? nil : sketch
        Trace.line("sketch walk adopted board=\(boardID.uuidString.prefix(8)) steps=\(steps.count)"
                   + " autoplay=\(live) waits_for=\(live ? "none" : "click_or_words")")
    }

    /// The click is a turn; Decide's `deepSketchWalkClick` starts the walk.
    func walkSketchMap(boardID: UUID, islandID: String) {
        Trace.line("sketch walk click board=\(boardID.uuidString.prefix(8)) island=\(islandID)")
        sketchWalkWaiting[boardID] = nil
        islandAction(boardID: boardID, islandID: islandID, action: IslandAction(
            actionType: "continue_conversation", paramsJSON: "{}", message: Walk.deepSketchClickText))
    }
}
