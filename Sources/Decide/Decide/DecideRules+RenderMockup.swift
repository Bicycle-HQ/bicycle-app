import Foundation
import Base

// `render_mockup`: the one owner of rendering a screen. Below `Thresholds.mockupFidelityCut`, a
// rough sketch on the whiteboard and an offer to render; at or above, the real screen from the
// project's code.

extension Decide.TurnRules {

    /// One short voice line, and the request the app writes the mockup from.
    func renderMockupPlan() -> Decide.TurnPlan {
        let words = heardWords.trimmingCharacters(in: .whitespacesAndNewlines)
        let loop = mockupLoopContext
        let request = QuestionLoop.showRequest(words: words, intent: loop.intent, decisions: loop.decisions,
                                               current: nil, place: .card)
        var made = plan(.answer, pieces: [voice()], budget: .oneAcknowledgingLine)
        let mockup = mockupRender(request: request, words: words, context: loop.source, into: &made)
        made.voiceTask = Self.mockupVoiceTask(mockup)
        return made
    }

    /// The fidelity is Jev's `fidelity` at `mockupFidelityCut`.
    @discardableResult
    func mockupRender(request: String, words: String, context: String,
                      into made: inout Decide.TurnPlan) -> Decide.MockupRender {
        let score = answers?.fidelity
        let fidelity: Decide.MockupRender.Fidelity = (score ?? 0) >= t.mockupFidelityCut ? .high : .low
        let island = board.islandInView
        let mockup = Decide.MockupRender(request: request, words: words, island: island, fidelity: fidelity,
                                         hasProjectFolder: board.hasProjectFolder)
        made.mockupRender = mockup
        func p(_ key: JevAnswers.Key) -> String {
            guard let options = answers?.probabilities[key.rawValue], !options.isEmpty else { return "unanswered" }
            return options.sorted { $0.value > $1.value }.map { "\($0.key)=\(Self.p($0.value))" }
                .joined(separator: ",")
        }
        made.planNotes.append("[canvas island-plan] render_mockup place=\(island.map { "island:\($0)" } ?? "new")"
                              + " fidelity=\(Self.p(score)) cut=\(Self.p(t.mockupFidelityCut))"
                              + " outcome=\(fidelity.rawValue)"
                              + " project_folder=\(board.hasProjectFolder ? "yes" : "no")"
                              + " real_screen=\(mockup.drawsRealScreen ? "yes" : "no")"
                              + " named_place=\(p(.namedPlace)) named_format=\(p(.namedFormat))"
                              + " purpose=\(p(.purpose)) l4_only=yes context=\(context)")
        return mockup
    }

    /// Says only that the work has started, never describing the picture before it lands or asking where to put it; the app speaks as each picture lands.
    static func mockupVoiceTask(_ mockup: Decide.MockupRender) -> String {
        let asked = "The person asked to see: \"\(mockup.words)\". "
        let rules = " Do not say the sketch or the screen is on the whiteboard or on a card yet: it is not drawn."
            + " Do not describe the screen or the sketch, do not ask whether to draw it or where to put it,"
            + " and do not name an agent."
        switch (mockup.fidelity, mockup.hasProjectFolder) {
        case (.low, _):
            return asked + "A rough sketch of the screen is being made now; it is not drawn yet. Say one short"
                + " sentence, in your own words, with both parts: you are sketching it now, and they can say"
                + " \"render it\" to see the real screen." + rules
        case (.high, true):
            return asked + "The real screen is being made from the project: first how it looks now, then with the"
                + " change. That takes a few minutes, and it shows on a card when it is ready. Say one short line,"
                + " in your own words: you are drawing the real screen now, and it shows when it is ready." + rules
        case (.high, false):
            return asked + "A render of the real screen is drawn from the project's code, and this board has no"
                + " project folder. A rough sketch of the screen is being made instead. Say one short line, in your"
                + " own words: a real-screen render needs the project folder, so for now you are sketching it."
                + rules
        }
    }

    /// The board's agent run or brainstorm, live or not, else the person's words; the brief carries the board.
    var mockupLoopContext: (intent: String, decisions: [String], source: String) {
        if let run = board.agentRun {
            return (run.goal.isEmpty ? run.request : run.goal, run.decisions.map(\.what), "agent_run")
        }
        if let session = board.brainstorm {
            return (session.saidBack.isEmpty ? session.request : session.saidBack, session.decisions.map(\.what),
                    "brainstorm")
        }
        return ("the screen named in the person's words and the recent conversation below", [], "words")
    }
}
