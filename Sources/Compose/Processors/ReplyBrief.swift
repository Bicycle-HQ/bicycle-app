import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard
import VoiceTurn

/// What one voice reply is told, as data. Built by `ReplyProcessor.replyBrief`, which resolves contradictions before `rendered` writes it with one template.
struct ReplyBrief: Sendable, Equatable {

    enum Owner: Sendable, Equatable {
        case voice
        /// A teaching opening: the pack's voice task says what to say first.
        case pack
        /// Bicycle speaks the plan's gist; the voice writes only the lines around it.
        case packGist(String)
        /// A step of the question loop: the loop's task says what to say.
        case loop
        /// The guide tour's block says what to say.
        case guide
        /// The guide block sets what to say and how long; only the turn's facts stay.
        case guideFeatures
        /// A correction passed to the running agent: the voice task says what
        /// to say.
        case receipt
        /// Something Bicycle noticed, one line each. Nobody spoke.
        case event([String])
    }

    enum Length: Sendable, Equatable {
        case unsaid
        case answerInFull
        /// A pack's own budget line (spoken gist, island gist, feedback).
        case packLine(String)
        case teachingSetup
        /// A short answer before Bicycle asks to draw it.
        case askToDraw
        case islandGist
        case islandList
        case sketchGist
        /// `packTask`: the pack's voice task says what to say, so the generic drawing line is left out.
        case drawingGist(packTask: Bool)
        case gist
        case viewMoved
        /// The place asked for is already in view; its spoken name.
        case alreadyInView(String)
        /// An island already answers the request; its spoken name.
        case alreadyOn(String)
        case whereOnBoard
        case walk(String)
        /// `placeOpen`: the walk may still move to an island. `redraw`: the person saw this example walked on its island.
        case process(placeOpen: Bool, redraw: Bool)
        case islandWalkSetup
        case acknowledge
        /// The island writer answers; the voice only says the answer is being added there.
        case addingAnswer
        case guessMeaning
        case askToRepeat
        case askWhichMeant
        case answerAndCheck(String)
    }

    enum FirstSentence: Sendable, Equatable {
        case unsaid
        case directAnswer
        /// Wins over `directAnswer` when the context does not cover the question.
        case whatContextHolds
    }

    enum Closing: Sendable, Equatable {
        case none
        /// `pausedWalk`: a walk is paused while the voice answers.
        case wordForWord(String, pausedWalk: Bool)
        case packLine(String)
        case handOffMapOffer
        /// The gist before an island that appears on its own; no question.
        case islandHold
        case sketchQuestion
        case drawingQuestion
    }

    enum AgentOffer: Sendable, Equatable {
        /// Another line owns it, or the turn has no closing.
        case unsaid
        case bicycleAsks
        case forbidden
    }

    /// What ran this turn, which is all the reply may claim.
    struct Claims: Sendable, Equatable {
        enum Did: Sendable, Equatable {
            case nothing
            /// A mockup is sketched off the plan.
            case sketching
            /// Never `nothing` when the plan starts work.
            case starting([String])
            case actions([String])
        }
        var did: Did
        /// The claim line also says to point at things on the board.
        var pointsAtBoard: Bool
        var stoppedNothing: Bool
        var openedNoTab: Bool
        /// A plan decided with no Jev: the reply says nothing about what the board holds.
        var appDecided = false
    }

    enum Background: Sendable, Equatable {
        case unsaid
        case nothingRuns
        /// The first two labels, quoted.
        case stillRuns(count: Int, labels: [String])

        init(_ board: Decide.BoardState) {
            guard !board.openTasks.isEmpty else {
                self = .nothingRuns
                return
            }
            let labels = board.openTasks.prefix(2).map { task -> String in
                let words = (task.taskLabel ?? task.brief).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                return "\"" + String(words.prefix(100)) + "\""
            }
            self = .stillRuns(count: board.openTasks.count, labels: labels)
        }

        var line: String? {
            switch self {
            case .unsaid:
                return nil
            case .nothingRuns:
                return "- No work was sent to an agent, and nothing runs in the background."
            case let .stillRuns(count, labels):
                return "- No new work was sent to an agent this turn. Work sent earlier still runs in the background ("
                    + (count == 1 ? "one task" : "\(count) tasks") + " for the agent: " + labels.joined(separator: "; ")
                    + (count > 2 ? "; and more" : "") + "). Do not say that nothing is running."
            }
        }
    }

    /// Whether the reply may mention an agent, the author or a brief.
    enum AgentTalk: Sendable, Equatable {
        case unsaid
        case never
        /// Only as one of the ways to go deeper that the pack's goals offer.
        case onlyAsSkillWay
    }

    /// What grounds the answer when the context does not cover the question.
    enum Grounding: Sendable, Equatable {
        case covered
        /// The loop's task owns the words; only the report rule stays.
        case loopOwns(noReport: Bool)
        /// `offerEnds`: the offer to look it up is the reply's one ending.
        case specific(noReport: Bool, canRecall: Bool, others: [String], agentSent: Bool, offerEnds: Bool)
        /// Specific details not in the context are answered one of `ways`.
        case gist(noReport: Bool, ways: [String])
    }

    var owner: Owner = .voice
    var length: Length = .unsaid
    var firstSentence: FirstSentence = .unsaid
    /// Before a picture: plain words, no term the picture has not shown yet.
    var plainWordsBeforePicture = false
    var saysReading = false
    var neverUnsure = false
    /// In order: a tool to call, the user scene, a report, what was said, what the view shows, what is ready.
    var facts: [String] = []
    var closing: Closing = .none
    var agentOffer: AgentOffer = .unsaid
    /// `nil` when the owner's block says what happened.
    var claims: Claims?
    var background: Background = .unsaid
    var agentTalk: AgentTalk = .unsaid
    var grounding: Grounding = .covered
    /// Lines that come after every other line and may override them.
    var notes: [String] = []

    /// Fixed order: owner, length, first sentence, reading, facts, closing, claims, background, grounding, notes.
    var rendered: String {
        if case let .packGist(frame) = owner {
            return ([frame] + notes).filter { !$0.isEmpty }.joined(separator: "\n")
        }
        var lines = [ReplyProcessor.instructionsHeader]
        lines += ownerLines
        lines += lengthLines
        if saysReading { lines.append(ReplyProcessor.sayReadingLine) }
        if neverUnsure { lines.append(ReplyProcessor.neverUnsureLine) }
        lines += facts
        lines += closingLines
        lines += claims?.lines ?? []
        lines += backgroundLines
        lines += groundingLines
        lines += notes
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private var ownerLines: [String] {
        switch owner {
        case .voice, .pack, .packGist: []
        case .loop: [LoopVoice.ownsTurnLine]
        case .guide: [ReplyProcessor.guideSpeaksLine]
        case .guideFeatures: [ReplyProcessor.guideSpeaksLine, ReplyProcessor.guideFeaturesShortLine]
        case .receipt: [ReplyProcessor.receiptOwnsTurnLine]
        case let .event(lines): lines
        }
    }

    private var firstSentenceText: String {
        switch firstSentence {
        case .unsaid: ""
        case .directAnswer: ReplyProcessor.firstSentenceLine
        case .whatContextHolds: ReplyProcessor.uncoveredFirstSentenceLine
        }
    }

    private var lengthLines: [String] {
        let first = firstSentenceText
        var lines: [String]
        switch length {
        case .unsaid:
            lines = []
        case .answerInFull:
            lines = ["- Answer the question itself."]
        case let .packLine(text):
            lines = [text]
        case .teachingSetup:
            lines = [ReplyProcessor.teachingSetupLine]
        case .askToDraw:
            lines = ["- At most two sentences about the subject, in your own words. Do not read the source back.",
                     first]
        case .islandGist:
            lines = [ReplyProcessor.islandPlanLines(first: first)]
        case .islandList:
            lines = [ReplyProcessor.listIslandPlanLine]
        case .sketchGist:
            lines = [ReplyProcessor.sketchPlanLines(first: first)]
        case let .drawingGist(packTask):
            lines = (packTask ? [] : [ReplyProcessor.drawingNewLine]) + [first]
        case .gist:
            lines = ["- At most two sentences about the subject.", first]
        case .viewMoved:
            lines = ["- The view moved to what the person asked about. In one or two sentences, explain what is there."]
        case let .alreadyInView(name):
            lines = ["- The view did not move: \(name) is already in view. Say so in a few words, then in one or two "
                + "sentences explain what is there."]
        case let .alreadyOn(name):
            lines = ["- The answer is already on \(name). Your first sentence is short and says so, like "
                + "\"It's already on \(name).\" Then answer the question from what that island holds."]
        case .whereOnBoard:
            lines = ["- In one or two sentences, tell the person where it is on the board, or that you cannot find it."]
        case let .walk(text):
            lines = [text]
        case let .process(placeOpen, redraw):
            lines = [placeOpen ? ReplyProcessor.processPlanLinePlaceOpen : ReplyProcessor.processPlanLine]
            if redraw { lines.append(ReplyProcessor.redrawPlanLine) }
        case .islandWalkSetup:
            lines = [ReplyProcessor.processPlanLinePlaceOpen]
        case .acknowledge:
            lines = ["- One short line that acknowledges what the person said. Do not answer it in full, and do not "
                + "ask a question."]
        case .addingAnswer:
            lines = ["- In one short sentence of your own, say you are adding the answer to the island it was asked "
                + "on. State no facts, do not guess the answer, and do not ask a question."]
        case .guessMeaning:
            lines = [ReplyProcessor.guessMeaningLine]
        case .askToRepeat:
            lines = [ReplyProcessor.askToRepeatLine]
        case .askWhichMeant:
            lines = [ReplyProcessor.askWhichMeantLine]
        case let .answerAndCheck(text):
            lines = [text]
        }
        if plainWordsBeforePicture { lines.append(ReplyProcessor.plainWordsBeforePictureLine) }
        return lines
    }

    private var closingLines: [String] {
        var lines: [String] = []
        switch closing {
        case .none:
            break
        case let .wordForWord(question, pausedWalk):
            lines.append((pausedWalk ? "- A walk is paused while you answer. End" : "- End")
                         + " the reply with this question, word for word: \"" + question
                         + "\" The question ends the reply.")
        case let .packLine(text):
            lines.append(text)
        case .handOffMapOffer:
            lines.append(ReplyProcessor.handOffMapOfferLine)
        case .islandHold:
            lines.append(ReplyProcessor.holdLine)
        case .sketchQuestion:
            lines.append("- After the two sentences, ask one short question about the sketch. The question ends the "
                         + "reply.")
        case .drawingQuestion:
            lines.append("- If you end on a question, ask about the drawing on the whiteboard.")
        }
        switch agentOffer {
        case .unsaid:
            break
        case .bicycleAsks:
            lines.append("- After your reply Bicycle itself asks whether to send an agent. Do not ask that yourself.")
        case .forbidden:
            lines.append("- Do not offer to send an agent or to look into it further.")
        }
        return lines
    }

    private var backgroundLines: [String] {
        var lines = [background.line].compactMap { $0 }
        switch agentTalk {
        case .unsaid:
            break
        case .never, .onlyAsSkillWay:
            lines.append("- Do not mention an agent, the author or a brief unless the person asked about them, "
                         + "and do not say you are handing anything off."
                         + (agentTalk == .onlyAsSkillWay ? " You may name a background agent only as one of the ways "
                            + "to go deeper that the presentation skill's goals offer." : ""))
        }
        return lines
    }

    private var groundingLines: [String] {
        switch grounding {
        case .covered:
            return []
        case let .loopOwns(noReport):
            return noReport ? [ReplyProcessor.noReportLine] : []
        case let .specific(noReport, canRecall, others, agentSent, offerEnds):
            return (noReport ? [ReplyProcessor.noReportLine] : [])
                + [ReplyProcessor.specificUncoveredLines(canRecall: canRecall, ways: others, agentSent: agentSent,
                                                         offerEnds: offerEnds)]
        case let .gist(noReport, ways):
            return (noReport ? [ReplyProcessor.noReportLine] : [])
                + ["- Your context may not cover every detail. That does not stop the answer: give the gist from what "
                    + "you have. Only specific names, paths, numbers or quotes that are not in your context are off "
                    + "limits; for those, " + ways.joined(separator: ", or ") + "."]
        }
    }
}

extension ReplyBrief.Claims {
    var lines: [String] {
        var lines: [String]
        let pointLine = pointsAtBoard && !appDecided ? " For something on the board, say where it is." : ""
        switch did {
        case .nothing:
            lines = [ReplyProcessor.noActionLine + pointLine]
        case let .starting(work):
            lines = [ReplyProcessor.startingLine(work) + pointLine]
        case .sketching:
            lines = ["- You may say that you are sketching it now, or drawing the real screen, as the task says."
                + " Do not say the sketch or the real screen is on the whiteboard, on a card or shown already,"
                + " do not describe it, and do not say you sent, moved or changed anything."]
        case let .actions(done):
            lines = ["- Actions this turn: " + done.joined(separator: "; ") + ". Claim no other action"
                + (pointsAtBoard ? "; for anything else on the board, say where it is." : ".")]
        }
        if stoppedNothing {
            lines.append("- Nothing was stopped, cancelled or ended this turn. Do not say you stopped, cancelled, "
                         + "ended or paused anything.")
        }
        if openedNoTab {
            lines.append("- No browser tab was opened. Do not say you opened a browser tab, a website or a video.")
        }
        if appDecided, case .nothing = did { lines.append(ReplyProcessor.appPlanBoardLine) }
        return lines
    }
}

extension ReplyProcessor {

    /// At the end of the cached part of the prompt, so only the turn's brief is new on each reply.
    static let replyRules = "Rules for every reply:\n"
        + "- Each reply comes with its own instructions at the end of this prompt. Follow them; never say them, "
        + "read them out or describe them.\n"
        + generalTermLine

    /// `gistFrame`: when Bicycle speaks the plan's gist itself. `noPictureAsked`: a picture was asked for and none is made.
    static func replyBrief(_ plan: Decide.TurnPlan, ran: [Decide.Action], board: Decide.BoardState,
                           canRecall: Bool, questionDropped: Bool = false, placeOpen: Bool = false,
                           voiceOwnsHandOff: Bool = false, dispatchHeld: Bool = false,
                           noPictureAsked: Bool = false, gistFrame: String? = nil) -> ReplyBrief {
        var brief: ReplyBrief
        if let gistFrame {
            brief = ReplyBrief()
            brief.owner = .packGist(gistFrame)
        } else {
            brief = planBrief(plan, ran: ran, board: board, canRecall: canRecall, questionDropped: questionDropped,
                              placeOpen: placeOpen, voiceOwnsHandOff: voiceOwnsHandOff, dispatchHeld: dispatchHeld)
        }
        if gistFrame != nil, let line = queuedQuestionLine(plan) { brief.notes.append(line) }
        if noPictureAsked { brief.notes.append(noPictureLine(asked: true)) }
        return brief
    }

    private static func planBrief(_ plan: Decide.TurnPlan, ran: [Decide.Action], board: Decide.BoardState,
                                  canRecall: Bool, questionDropped: Bool, placeOpen: Bool,
                                  voiceOwnsHandOff: Bool, dispatchHeld: Bool) -> ReplyBrief {
        var brief = ReplyBrief()
        // The guide tour's feature segments: only the turn's facts stay.
        if board.guideTour, board.guideHoldsSideEffects {
            brief.owner = .guideFeatures
            let released = plan.guideReleasedWork != nil
            if plan.guideHeldWork != nil { brief.facts.append(guideHeldWorkLine) }
            if released { brief.facts.append(guideReleasedWorkLine) }
            if let report = plan.report { brief.facts.append(reportLines(report)) }
            // The released request is told as starting, never as done.
            let done = ran.compactMap { action -> String? in
                if released, case .dispatch = action { return nil }
                return describe(action, board: board)
            }
            brief.claims = claims(plan, ran: ran, done: done, starting: released ? [guideReleasedWork] : [],
                                  pointsAtBoard: false, sketches: false)
            if !sendsWork(plan), !released { brief.background = .init(board) }
            return brief
        }
        if plan.guideSpeaks {
            brief.owner = .guide
            if plan.guideHeldWork != nil { brief.facts.append(guideHeldWorkLine) }
            return brief
        }
        if sendsReceiptWithVoice(plan) {
            brief.owner = .receipt
            return brief
        }

        let island = plan.pieces.contains { if case .island = $0.content { true } else { false } }
        let sketch = plan.pieces.contains { $0.id.hasPrefix("sketch:") }
        let drawing = plan.pieces.contains { if case .whiteboard = $0.content { true } else { false } }
        let stepwise = plan.pieces.contains { if case .steps = $0.content { true } else { false } }
        let clarifies = plan.voiceBudget.clarifies
        let gistTurn = isSpokenGistTurn(plan, board: board)
        let browser = opensBrowserTab(plan)
        // When the context does not cover the question, the first sentence says what it holds.
        let groundingGoal = plan.grounding == .uncovered && !browser && !clarifies && !plan.loopSpeaks
        let first: ReplyBrief.FirstSentence = groundingGoal ? .whatContextHolds : .directAnswer

        if plan.loopSpeaks {
            brief.owner = .loop
        } else {
            switch plan.voiceBudget {
            case .gistAndNudge where preparesTeachingWalk(plan):
                if voiceSpeaksScene(plan) { brief.owner = .pack } else { brief.length = .teachingSetup }
            case .full where plan.answersFeedback:
                if let line = skillPrompt(plan, "voice_explanation_feedback", board: board) {
                    brief.length = .packLine(line)
                }
            case .full:
                brief.length = plan.answeredOn.map { .alreadyOn(spokenName($0, board: board)) } ?? .answerInFull
            case .gistAndNudge:
                if case .drawOnBoard = plan.offer?.kind {
                    brief.length = .askToDraw
                    brief.firstSentence = first
                } else if gistTurn, let line = skillPrompt(plan, "voice_spoken_gist") {
                    brief.length = .packLine(line)
                } else if island, let line = skillPrompt(plan, "voice_island_gist") {
                    brief.length = .packLine(line)
                } else if island, plan.namesListItems {
                    brief.length = .islandList
                } else if island {
                    brief.length = .islandGist
                    brief.firstSentence = first
                } else if sketch {
                    brief.length = .sketchGist
                    brief.firstSentence = first
                } else if drawing {
                    let packTask = plan.voiceTask?.isEmpty == false
                        && (plan.skillSection != nil || plan.authorSkill != nil)
                    brief.length = .drawingGist(packTask: packTask)
                    brief.firstSentence = first
                } else {
                    brief.length = .gist
                    brief.firstSentence = first
                }
                brief.plainWordsBeforePicture = drawing || sketch
            case .short:
                if ran.contains(where: { if case .show = $0 { true } else { false } }) {
                    brief.length = .viewMoved
                } else if case let .show(address) = plan.intent, board.place(at: address) != nil {
                    brief.length = .alreadyInView(spokenName(address, board: board))
                } else if !asksBeforePicture(plan) {
                    brief.length = .whereOnBoard
                }
            case .walk:
                brief.length = .walk(walkPlanLines(plan, board: board))
            case .oneAcknowledgingLine where stepwise:
                // The walk explains the parts step by step; the voice only opens it.
                brief.length = .process(placeOpen: placeOpen, redraw: plan.redrawOf != nil)
            case .oneAcknowledgingLine where plan.skillSection?.walksLoop == true:
                brief.length = .islandWalkSetup
            case .oneAcknowledgingLine where plan.writerAnswers && plan.intent == .answer:
                brief.length = .addingAnswer
            case .oneAcknowledgingLine:
                brief.length = .acknowledge
            case .guessMeaning:
                brief.length = .guessMeaning
            case .askToRepeat:
                brief.length = .askToRepeat
            case .askWhichMeant:
                brief.length = .askWhichMeant
            case .answerAndCheck:
                brief.length = .answerAndCheck(answerAndCheckLines(plan))
            case .none:
                break
            }
        }

        brief.saysReading = plan.reading == .likely && !gistTurn && !clarifies && !preparesTeachingWalk(plan)
        brief.neverUnsure = plan.reading != nil && !gistTurn && !clarifies && !groundingGoal

        if plan.intent == .openBrowser { brief.facts.append(openBrowserLine) }
        if walksAfterReply(plan), plan.skillSection?.scene != nil, !gistTurn, let scene = board.userScene,
           let line = skillPrompt(plan, "voice_user_scene", filling: ["scene": sceneMaterial(scene)]) {
            brief.facts.append(line)
        }
        if let report = plan.report { brief.facts.append(reportLines(report)) }
        if plan.afterHoldingLine { brief.facts.append(afterHoldingLine) }
        if startsDeeperCheck(plan), let line = skillPrompt(plan, "voice_deeper_check") { brief.facts.append(line) }
        if plan.guideHeldWork != nil { brief.facts.append(guideHeldWorkLine) }
        if questionDropped, !gistTurn, !plan.loopSpeaks { brief.facts.append(droppedQuestionLine) }
        // The view on a whole island: the voice may describe only what is shown.
        let islandRoot = ran.lazy.compactMap { action -> String? in
            guard case let .show(address) = action, address.part == nil,
                  let place = board.places.first(where: { $0.address == address }), place.kind == .island
            else { return nil }
            return spokenName(address, board: board)
        }.first
        if let name = islandRoot {
            brief.facts.append("- The view shows the whole of \(name), not one part of it. Do not say the person "
                               + "is looking at a particular diagram, table or list in it.")
        }
        // A map action the plan made that did not run is told as such.
        let mapNotRun = plan.actions.contains { action in
            if case .changeMap = action { return !ran.contains(action) }
            return false
        }
        if mapNotRun, let status = mapStatus("not_run", board: board) { brief.facts.append("- " + status) }
        if let line = mapFactLine(board) { brief.facts.append(line) }
        if let line = readyLine(board) { brief.facts.append(line) }

        if !plan.loopSpeaks {
            (brief.closing, brief.agentOffer) = closingMove(plan)
        }

        let deeper = startsDeeperCheck(plan)
        let done = ran.compactMap { action -> String? in
            if deeper, case .dispatch = action { return nil }
            // The request stops for the person before it is sent.
            if dispatchHeld, case .dispatch = action { return heldDispatchAction }
            // No notice was said this turn, so the hand-off is the voice's.
            if voiceOwnsHandOff, case .dispatch = action { return voiceHandOffAction }
            return describe(action, board: board)
        }
        brief.claims = claims(plan, ran: ran, done: done, starting: deeper ? [deeperWork] : [],
                              pointsAtBoard: !plan.loopSpeaks, sketches: true)

        if !sendsWork(plan) {
            brief.background = .init(board)
            brief.agentTalk = speaksForSkill(plan) ? .onlyAsSkillWay : .never
        }

        if plan.grounding == .uncovered, !browser, !clarifies {
            let noReport = board.reports.isEmpty
            var others: [String] = []
            if !board.openTasks.isEmpty { others.append("say the running task will answer it") }
            if board.finishedAnswer != nil { others.append("point at the finished answer on the board") }
            if plan.loopSpeaks {
                brief.grounding = .loopOwns(noReport: noReport)
            } else if plan.specificUncovered {
                // One ending: the offer to look it up, unless Bicycle's own question ends the reply.
                var bicycleAsks = false
                if case .wordForWord = brief.closing { bicycleAsks = true }
                if !bicycleAsks { brief.closing = .none }
                brief.grounding = .specific(noReport: noReport, canRecall: canRecall, others: others,
                                            agentSent: voiceOwnsHandOff || plan.queuesForDeepRun != nil,
                                            offerEnds: !bicycleAsks)
            } else {
                let ways = ["say you don't know that detail yet"]
                    + (canRecall ? ["call recall when your context has nothing on the subject"] : [])
                    + others
                brief.grounding = .gist(noReport: noReport, ways: ways)
            }
        }

        if let line = queuedQuestionLine(plan) { brief.facts.append(line) }
        if let line = latestRunLine(plan, board: board) { brief.notes.append(line) }
        return brief
    }

    /// Answer now, fill later: answered from the board at once; the deep run adds to it. `nil` when nothing is queued.
    static func queuedQuestionLine(_ plan: Decide.TurnPlan) -> String? {
        guard plan.queuesForDeepRun != nil else { return nil }
        let skill = plan.authorSkill.flatMap { PresentationSkillRegistry.shared.skill($0) }
        return skill?.presentation.prompt("queued_question")
            ?? "- Answer now from what the board holds. The deeper read of this subject is still working; its fuller "
            + "answer will be added to the same place on the island when it lands. Say that in your own words, in one "
            + "short sentence."
    }

    /// One closing only: Bicycle's question, the pack's closing or the plan's named next layer; else none.
    static func closingMove(_ plan: Decide.TurnPlan) -> (ReplyBrief.Closing, ReplyBrief.AgentOffer) {
        if preparesTeachingWalk(plan) || asksBeforePicture(plan) { return (.none, .unsaid) }
        let island = plan.pieces.contains { if case .island = $0.content { true } else { false } }
        let sketch = plan.pieces.contains { $0.id.hasPrefix("sketch:") }
        let drawing = plan.pieces.contains { if case .whiteboard = $0.content { true } else { false } }
        let gist = plan.voiceBudget == .gistAndNudge
        var closing: ReplyBrief.Closing = .none
        if case .continueWalk = plan.offer?.kind {
            // The walk never goes on by itself.
            closing = .wordForWord(Decide.Line.continueWalk, pausedWalk: true)
        } else if case .drawOnBoard = plan.offer?.kind {
            closing = .wordForWord(Decide.Line.drawOnBoard, pausedWalk: false)
        } else if walksAfterReply(plan) {
            // The offer waits for the walk's last frame.
            if let line = skillPrompt(plan, "voice_walk_follows") { closing = .packLine(line) }
        } else if handsOffWithMapOffer(plan) {
            closing = .handOffMapOffer
        } else if [.oneAcknowledgingLine, .none, .walk, .guessMeaning, .askToRepeat, .askWhichMeant, .answerAndCheck]
            .contains(plan.voiceBudget) {
        } else if island, gist, !plan.specificUncovered, case .walkFlowchart = plan.offer?.kind {
            // Offered only when the answer is not known to be uncovered.
            closing = .wordForWord(Decide.Line.walkFlowchart, pausedWalk: false)
        } else if island, gist, let nudge = skillPrompt(plan, "voice_nudge") {
            closing = .packLine(nudge)
        } else if case .waysDeeper = plan.offer?.kind, let asked = plan.offer?.asked {
            closing = .wordForWord(asked, pausedWalk: false)
        } else if island, gist {
            closing = .islandHold
        } else if sketch, gist {
            closing = .sketchQuestion
        } else if drawing {
            closing = .drawingQuestion
        } else if !gist, let nudge = packNudge(plan) {
            closing = .packLine(nudge)
        }
        let agentOffer: ReplyBrief.AgentOffer
        if case .sendAgent = plan.offer?.kind {
            agentOffer = .bicycleAsks
        } else if plan.voiceBudget == .answerAndCheck || (plan.specificUncovered && !opensBrowserTab(plan))
                    || speaksForSkill(plan) || handsOffWithMapOffer(plan) {
            agentOffer = .unsaid
        } else {
            agentOffer = .forbidden
        }
        return (closing, agentOffer)
    }

    /// `sketches`: a mockup sketched off the plan may be named when nothing else ran.
    static func claims(_ plan: Decide.TurnPlan, ran: [Decide.Action], done: [String], starting: [String] = [],
                       pointsAtBoard: Bool, sketches: Bool) -> ReplyBrief.Claims {
        var stops = (plan.actions + ran).contains {
            if case let .send(ref) = $0 { return ref.action == .stop || ref.action == .cancel }
            return false
        }
        if case .control = plan.intent { stops = true }
        let opens = opensBrowserTab(plan) || ran.contains {
            if case .openBrowserTab = $0 { return true }
            return false
        }
        let did: ReplyBrief.Claims.Did
        if !done.isEmpty {
            did = .actions(done + starting.map { "starting: " + $0 + " (you may say it is starting)" })
        } else if !starting.isEmpty {
            did = .starting(starting)
        } else if sketches, plan.mockupRender != nil {
            did = .sketching
        } else {
            did = .nothing
        }
        return ReplyBrief.Claims(did: did, pointsAtBoard: pointsAtBoard, stoppedNothing: !stops, openedNoTab: !opens,
                                 appDecided: plan.source == .app)
    }

    static func eventBrief(_ plan: Decide.TurnPlan, ran: [Decide.Action], board: Decide.BoardState) -> ReplyBrief {
        var brief = ReplyBrief()
        let context = (plan.eventContext ?? "").split(separator: "\n").map { "- " + String($0) }
        brief.owner = .event(context)
        // A reply to a drawing says nothing about the view.
        let drawing = plan.showsInPlace
        let done = ran.filter { action in
            guard drawing, case .show = action else { return true }
            return false
        }.compactMap { describe($0, board: board) }
        brief.claims = claims(plan, ran: ran, done: done, pointsAtBoard: false, sketches: false)
        brief.background = .init(board)
        brief.notes = ["- " + SpokenFailure.rule]
        return brief
    }
}
