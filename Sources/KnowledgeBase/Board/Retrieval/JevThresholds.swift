import Base
import Foundation

/// Dev-mode storage of Jev's cut-offs; `plan()` reads `Decide.Thresholds`, built from these. Stored
/// values apply only while dev mode is on.
public struct JevThresholds: Sendable, Equatable {
    /// A `noise` turn Jev is at least this sure of is not answered. Stored under its old name.
    public var shouldRespond: Double
    public var requestIntelligible: Double
    /// `needs_work`: from this up to `backgroundWork`, Canvas asks whether to send an agent.
    public var backgroundWorkOffer: Double
    /// `needs_work`: at or above this, the turn dispatches.
    public var backgroundWork: Double
    public var taskSpecified: Double
    /// `task_action` refine: at or above this the running task is replaced by the refined brief.
    public var continuesRunningTask: Double
    /// `task_action` stop or cancel: at or above this the voice model's cancel or reroute is carried out.
    public var stopsRunningTask: Double
    public var explicitBackgroundAction: Double
    public var acceptsPendingOffer: Double
    public var declinesPendingOffer: Double
    public var fileKeepAtLeast: Double
    public var fileDropBelow: Double
    /// `needs_board_memory` on a speculative call: at or above this, speculative RAG starts.
    public var needsBoardMemory: Double
    /// Rerank: candidates Jev scores below this are dropped. `nil` drops nothing.
    public var relevanceFloor: Double?
    /// `collaborate_on_board` at or above this puts an answer with no named place on the whiteboard as a sketch.
    public var collaborateOnBoard: Double
    /// A `turn_kind` or `named_place` choice below this falls to the default branch.
    public var choiceConfidenceFloor: Double
    /// `answer_size` (1 to 5): at or above this the answer builds an island. Not a `Cut`.
    public var answerSizeIslandFrom: Double
    public var wantsWalk: Double = Decide.Thresholds.shipped.wantsWalkCut
    /// `walk_subject` at or above this names the walk's island.
    public var walkSubject: Double = Decide.Thresholds.shipped.walkSubjectCut
    /// `control_kind` stop at or above this, with a task running, stops it whatever the turn kind.
    public var controlStop: Double = Decide.Thresholds.shipped.controlStopCut
    /// `control_kind` maximize or restore at or above this resizes the island.
    public var controlResize: Double = Decide.Thresholds.shipped.controlResizeCut
    /// `control_kind` start_server or stop_server at or above this acts on a preview's server.
    public var controlServe: Double = Decide.Thresholds.shipped.controlServeCut
    /// Lowest of `wants_website`, `url_known`, `best_route` at or above this opens a tab or sends a browser agent.
    public var browserAct: Double = Decide.Thresholds.shipped.browserAct
    /// Either browser score from this up to `browserAct` asks whether to open the tab or act on the site.
    public var browserAsk: Double = Decide.Thresholds.shipped.browserAsk
    /// `agent_can_start` at or above this opens the agent run; from `agentStartsAsk` Bicycle asks
    /// brainstorm or one-shot; below it the brainstorm opens.
    public var agentStartsAct: Double = Decide.Thresholds.shipped.agentStartsAct
    public var agentStartsAsk: Double = Decide.Thresholds.shipped.agentStartsAsk
    public var brainstormApprove: Double = Decide.Thresholds.shipped.brainstormApprove
    /// While a loop question is asked, `answers_question` or `answer` at or above this records the words as the answer.
    public var loopAnswer: Double = Decide.Thresholds.shipped.loopAnswer
    /// The move question's send option at or above this sends the brief now.
    public var loopSend: Double = Decide.Thresholds.shipped.loopSend
    /// `says_wait` at or above this holds the loop until the person speaks or clicks.
    public var loopWait: Double = Decide.Thresholds.shipped.loopWait
    /// `enough_to_start` P(level 2 or 3) above this stops questions and offers to send.
    public var loopEnough: Double = Decide.Thresholds.shipped.loopEnoughCut
    /// `person_act` P(act) at or above this lets a skill step send, pick or hand off.
    public var personAct: Double = Decide.Thresholds.shipped.personActCut
    /// A brainstorm refill question with 1 - P(`decided_by` none) at or above this is dropped as already decided.
    public var brainstormDecided: Double = Decide.Thresholds.shipped.brainstormDecidedCut
    /// A brainstorm fill question with P(`request_answers`) at or above this is dropped as already answered.
    public var brainstormRequestAnswered: Double = Decide.Thresholds.shipped.brainstormRequestAnsweredCut
    /// Answered questions before Jev is asked whether there is enough. A count.
    public var loopEnoughAfter: Double = Double(Decide.Thresholds.shipped.loopEnoughAfter)
    /// Hard cap on answered questions in a loop. A count.
    public var loopQuestionCap: Double = Double(Decide.Thresholds.shipped.loopQuestionCap)
    /// `task_action` stop plus cancel, from this up to `stopsRunningTask`, asks whether to stop the task.
    public var stopsRunningTaskAsk: Double = Decide.Thresholds.shipped.stopsRunningTaskAsk
    /// `subject_on_board` at or above this: an island is about the walk's subject.
    public var subjectOnBoard: Double = Decide.Thresholds.shipped.subjectOnBoardCut
    /// A below-floor `target` on an existing island at or above this (and above `none`) puts the answer there.
    public var islandGuess: Double = Decide.Thresholds.shipped.islandGuessFloor
    /// A passage the voice received goes to the island's author when Jev says needed at or above this.
    public var authorPassage: Double = Decide.Thresholds.shipped.authorPassageCut
    /// `one_reading` (0 to 3): below this Canvas asks. Not a `Cut`.
    public var oneReadingAskBelow: Double = Decide.Thresholds.shipped.oneReadingAskBelow
    /// A voice edit's `which_part` at or above this names the block; below, Canvas asks between the top two.
    public var editPartConfidence: Double = Decide.Thresholds.shipped.editPartConfidence
    /// `answer_in_context` below this, with partial or complete coverage on a project respond turn, sends a lookup agent.
    public var answerInContext: Double = Decide.Thresholds.shipped.answerInContextCut
    /// A support explanation way is added at or above this U.
    public var explainWayCost: Double = Decide.Thresholds.shipped.explainWayCostLine
    /// `you_can_change_it` at or above this puts the walk on the whiteboard.
    public var explainWayPlace: Double = Decide.Thresholds.shipped.explainWayPlaceCut
    /// With no process in a walked way, the island takes the best way needing no example at or above this U.
    public var explainWayFallback: Double = Decide.Thresholds.shipped.explainWayFallbackCut
    /// `named_picture` at or above this makes the named kind the main way.
    public var namedPicture: Double = Decide.Thresholds.shipped.namedPictureCut
    /// `on_data_structure` at or above this lets a non-whiteboard pack put its example and walk on the whiteboard.
    public var learnWhiteboard: Double = Decide.Thresholds.shipped.learnWhiteboardCut
    /// On a concept follow-up, `on_data_structure` at or above this plans the whiteboard walk. PROVISIONAL.
    public var askDrawHigh: Double = Decide.Thresholds.shipped.askDrawHigh
    /// From this up to `askDrawHigh` the voice answers short and offers the whiteboard. PROVISIONAL.
    public var askDrawLow: Double = Decide.Thresholds.shipped.askDrawLow
    /// The held pack's `skill` and `pack_layer` at or above this keep the turn in the pack.
    public var packFollowUp: Double = Decide.Thresholds.shipped.packFollowUpCut
    /// A main way's U at or above this explains as a process whatever `answer_shape` says.
    public var explainWayGate: Double = Decide.Thresholds.shipped.explainWayGate
    /// While drawing, a `drawing_speech` option addressing Canvas at or above this gets a reply.
    public var drawingSpeechReply: Double = Decide.Thresholds.shipped.drawingSpeechReplyCut
    /// During a paused walk, `purpose` see_thing at or above this writes a label beside the paused step.
    public var frameAnswerSee: Double = Decide.Thresholds.shipped.frameAnswerSeeCut
    /// On the pull request pack, `target` ready-map at or above this shows the code map first.
    public var codeMapFirst: Double = Decide.Thresholds.shipped.codeMapFirstCut
    /// `which_task` top choice at or above this routes to that task; below, a work turn opens a new task.
    public var whichTask: Double = Decide.Thresholds.shipped.whichTaskCut
    /// A Jev-answered lookup may change files only at or above this `changes_project`.
    public var changesProject: Double = Decide.Thresholds.shipped.changesProjectCut
    /// How far the top `which_action` must lead the next before it is taken.
    public var whichActionMargin: Double = Decide.Thresholds.shipped.whichActionMargin
    /// Work bands: `which_action` work share below ask answers, ask..act asks, above acts.
    public var workShareAsk: Double = Decide.Thresholds.shipped.workShareAsk
    public var workShareAct: Double = Decide.Thresholds.shipped.workShareAct
    /// A draw/island tie closer than this, under `placeTieCeiling`, asks where. Provisional.
    public var placeTieMargin: Double = Decide.Thresholds.shipped.placeTieMargin
    public var placeTieCeiling: Double = Decide.Thresholds.shipped.placeTieCeiling
    /// Top two `walk_subject` islands closer than this ask which to walk. PROVISIONAL.
    public var islandTieMargin: Double = Decide.Thresholds.shipped.islandTieMargin
    /// `follows_up` top place at or above this takes the follow-up.
    public var followUpFloor: Double = Decide.Thresholds.shipped.followUpFloor
    /// `same_answer` at or above this answers from the island that holds it; no new island.
    public var sameAnswer: Double = Decide.Thresholds.shipped.sameAnswerCut
    /// `fidelity` at or above this renders the real screen from code; below, steps are drawn.
    public var mockupFidelity: Double = Decide.Thresholds.shipped.mockupFidelityCut
    /// Act and ask cuts of the five combined scores. Each ask stays below its act.
    public var visualAct: Double = Decide.Thresholds.shipped.visualAct
    public var visualAsk: Double = Decide.Thresholds.shipped.visualAsk
    public var islandAct: Double = Decide.Thresholds.shipped.islandAct
    public var islandAsk: Double = Decide.Thresholds.shipped.islandAsk
    public var aboutProjectAct: Double = Decide.Thresholds.shipped.aboutProjectAct
    public var aboutProjectAsk: Double = Decide.Thresholds.shipped.aboutProjectAsk
    public var walkIslandAct: Double = Decide.Thresholds.shipped.walkIslandAct
    public var walkIslandAsk: Double = Decide.Thresholds.shipped.walkIslandAsk
    public var runningTaskAct: Double = Decide.Thresholds.shipped.runningTaskAct
    public var runningTaskAsk: Double = Decide.Thresholds.shipped.runningTaskAsk
    /// Most explanation pieces, 1 to 3. Not a `Cut`.
    public var explainWayMaxPieces: Double = Double(Decide.Thresholds.shipped.explainWayMaxPieces)
    /// The `request_finished` and `detailed_brief` cuts and the unfinished-request wait (seconds).
    public var briefReview: BriefReviewPolicy = Decide.Thresholds.shipped.briefReview
    /// Seconds a turn waits for Jev while a caret or writing focus is active.
    public var caretWaitSeconds: Double = Decide.Thresholds.shipped.caretWaitCap
    /// `needs_images` at or above this gives a respond turn an island.
    public var visualNeedsImages: Double = Decide.Thresholds.shipped.visualNeedsImagesCut
    /// The same for `explanation_need` (0 to 4). Not a `Cut`.
    public var visualExplanationNeed: Double = Decide.Thresholds.shipped.visualExplanationNeedCut
    /// Seconds after a pasted pull request for the person to speak before the voice offers to dive in.
    public var pasteOpeningWaitSeconds: Double = JevThresholds.pasteOpeningWaitDefault

    public init(shouldRespond: Double, requestIntelligible: Double, backgroundWorkOffer: Double,
                backgroundWork: Double, taskSpecified: Double, continuesRunningTask: Double,
                stopsRunningTask: Double, explicitBackgroundAction: Double, acceptsPendingOffer: Double,
                declinesPendingOffer: Double, fileKeepAtLeast: Double, fileDropBelow: Double,
                relevanceFloor: Double?,
                needsBoardMemory: Double = Decide.Thresholds.shipped.needsBoardMemory,
                collaborateOnBoard: Double = TurnProgram.collaborateOnBoardThreshold,
                choiceConfidenceFloor: Double = TurnProgram.choiceConfidenceFloor,
                answerSizeIslandFrom: Double = TurnProgram.answerSizeIslandFrom) {
        self.shouldRespond = shouldRespond
        self.requestIntelligible = requestIntelligible
        self.backgroundWorkOffer = backgroundWorkOffer
        self.backgroundWork = backgroundWork
        self.taskSpecified = taskSpecified
        self.continuesRunningTask = continuesRunningTask
        self.stopsRunningTask = stopsRunningTask
        self.explicitBackgroundAction = explicitBackgroundAction
        self.acceptsPendingOffer = acceptsPendingOffer
        self.declinesPendingOffer = declinesPendingOffer
        self.fileKeepAtLeast = fileKeepAtLeast
        self.fileDropBelow = fileDropBelow
        self.relevanceFloor = relevanceFloor
        self.needsBoardMemory = needsBoardMemory
        self.collaborateOnBoard = collaborateOnBoard
        self.choiceConfidenceFloor = choiceConfidenceFloor
        self.answerSizeIslandFrom = answerSizeIslandFrom
    }

    /// The rerank floor ships as no floor. The noise cut is not in `Decide.Thresholds`; it is the ordinary Noul boundary.
    public static let shipped: JevThresholds = {
        let decide = Decide.Thresholds.shipped
        return JevThresholds(
            shouldRespond: 0.5,
            requestIntelligible: decide.requestIntelligible,
            backgroundWorkOffer: decide.needsWorkOffer,
            backgroundWork: decide.needsWork,
            taskSpecified: decide.taskSpecified,
            continuesRunningTask: decide.continuesRunningTask,
            stopsRunningTask: decide.stopsRunningTask,
            explicitBackgroundAction: decide.explicitBackgroundAction,
            acceptsPendingOffer: decide.acceptsPendingOffer,
            declinesPendingOffer: decide.declinesPendingOffer,
            fileKeepAtLeast: BoardFilesInPlay.keepAtLeast,
            fileDropBelow: BoardFilesInPlay.dropBelow,
            relevanceFloor: nil,
            needsBoardMemory: decide.needsBoardMemory,
            collaborateOnBoard: decide.collaborateOnBoard,
            choiceConfidenceFloor: decide.choiceConfidenceFloor,
            answerSizeIslandFrom: decide.answerSizeIslandFrom)
    }()

    public static func effective(devModeOn: Bool, stored: JevThresholds) -> JevThresholds {
        devModeOn ? stored : .shipped
    }

    /// Dev mode replaces `BoardRetrievalSettings.jevRelevanceFloor` only while on.
    public static func effectiveRelevanceFloor(devModeOn: Bool, stored: JevThresholds,
                                               setting: Double?) -> Double? {
        devModeOn ? stored.relevanceFloor : setting
    }

    // MARK: - The cut-offs one at a time

    /// Each cut-off except the rerank floor, which may be absent.
    public enum Cut: String, CaseIterable, Sendable {
        case shouldRespond, requestIntelligible
        case backgroundWorkOffer, backgroundWork
        case continuesRunningTask, stopsRunningTask, stopsRunningTaskAsk, controlStop, controlResize, controlServe
        case browserAct, browserAsk
        case agentStartsAct, agentStartsAsk, brainstormApprove, loopAnswer, loopSend, loopWait, loopEnough
        case personAct
        case brainstormDecided, brainstormRequestAnswered
        case taskSpecified
        case acceptsPendingOffer, declinesPendingOffer
        case explicitBackgroundAction
        case fileKeepAtLeast, fileDropBelow
        case needsBoardMemory
        case collaborateOnBoard, choiceConfidenceFloor
        case wantsWalk, walkSubject, subjectOnBoard
        case islandGuess
        case authorPassage
        case editPartConfidence
        case requestFinished, detailedBrief
        case answerInContext
        case explainWayCost, explainWayPlace, explainWayFallback, namedPicture, explainWayGate, learnWhiteboard, packFollowUp
        case askDrawHigh, askDrawLow
        case drawingSpeechReply, frameAnswerSee
        case codeMapFirst
        case whichTask
        case changesProject
        case whichActionMargin
        case workShareAsk, workShareAct
        case placeTieMargin, placeTieCeiling, islandTieMargin, followUpFloor, sameAnswer
        case mockupFidelity
        case visualAct, visualAsk, islandAct, islandAsk, aboutProjectAct, aboutProjectAsk
        case walkIslandAct, walkIslandAsk, runningTaskAct, runningTaskAsk
        case visualNeedsImages

        var keyPath: WritableKeyPath<JevThresholds, Double> {
            switch self {
            case .shouldRespond: \.shouldRespond
            case .requestIntelligible: \.requestIntelligible
            case .backgroundWorkOffer: \.backgroundWorkOffer
            case .backgroundWork: \.backgroundWork
            case .continuesRunningTask: \.continuesRunningTask
            case .stopsRunningTask: \.stopsRunningTask
            case .stopsRunningTaskAsk: \.stopsRunningTaskAsk
            case .browserAct: \.browserAct
            case .browserAsk: \.browserAsk
            case .agentStartsAct: \.agentStartsAct
            case .agentStartsAsk: \.agentStartsAsk
            case .brainstormApprove: \.brainstormApprove
            case .loopAnswer: \.loopAnswer
            case .loopSend: \.loopSend
            case .loopWait: \.loopWait
            case .loopEnough: \.loopEnough
            case .personAct: \.personAct
            case .brainstormDecided: \.brainstormDecided
            case .brainstormRequestAnswered: \.brainstormRequestAnswered
            case .controlStop: \.controlStop
            case .controlResize: \.controlResize
            case .controlServe: \.controlServe
            case .taskSpecified: \.taskSpecified
            case .acceptsPendingOffer: \.acceptsPendingOffer
            case .declinesPendingOffer: \.declinesPendingOffer
            case .explicitBackgroundAction: \.explicitBackgroundAction
            case .fileKeepAtLeast: \.fileKeepAtLeast
            case .fileDropBelow: \.fileDropBelow
            case .needsBoardMemory: \.needsBoardMemory
            case .collaborateOnBoard: \.collaborateOnBoard
            case .choiceConfidenceFloor: \.choiceConfidenceFloor
            case .wantsWalk: \.wantsWalk
            case .walkSubject: \.walkSubject
            case .subjectOnBoard: \.subjectOnBoard
            case .islandGuess: \.islandGuess
            case .authorPassage: \.authorPassage
            case .editPartConfidence: \.editPartConfidence
            case .requestFinished: \.briefReview.finishedCut
            case .detailedBrief: \.briefReview.detailedCut
            case .answerInContext: \.answerInContext
            case .explainWayCost: \.explainWayCost
            case .explainWayPlace: \.explainWayPlace
            case .explainWayFallback: \.explainWayFallback
            case .namedPicture: \.namedPicture
            case .explainWayGate: \.explainWayGate
            case .learnWhiteboard: \.learnWhiteboard
            case .packFollowUp: \.packFollowUp
            case .askDrawHigh: \.askDrawHigh
            case .askDrawLow: \.askDrawLow
            case .drawingSpeechReply: \.drawingSpeechReply
            case .frameAnswerSee: \.frameAnswerSee
            case .codeMapFirst: \.codeMapFirst
            case .whichTask: \.whichTask
            case .changesProject: \.changesProject
            case .whichActionMargin: \.whichActionMargin
            case .workShareAsk: \.workShareAsk
            case .workShareAct: \.workShareAct
            case .placeTieMargin: \.placeTieMargin
            case .placeTieCeiling: \.placeTieCeiling
            case .islandTieMargin: \.islandTieMargin
            case .followUpFloor: \.followUpFloor
            case .sameAnswer: \.sameAnswer
            case .mockupFidelity: \.mockupFidelity
            case .visualAct: \.visualAct
            case .visualAsk: \.visualAsk
            case .islandAct: \.islandAct
            case .islandAsk: \.islandAsk
            case .aboutProjectAct: \.aboutProjectAct
            case .aboutProjectAsk: \.aboutProjectAsk
            case .walkIslandAct: \.walkIslandAct
            case .walkIslandAsk: \.walkIslandAsk
            case .runningTaskAct: \.runningTaskAct
            case .runningTaskAsk: \.runningTaskAsk
            case .visualNeedsImages: \.visualNeedsImages
            }
        }

        /// The partner this cut must stay below (`true`) or above (`false`), for ordered pairs.
        var partner: (cut: Cut, isBelow: Bool)? {
            switch self {
            case .backgroundWorkOffer: (.backgroundWork, true)
            case .backgroundWork: (.backgroundWorkOffer, false)
            case .declinesPendingOffer: (.acceptsPendingOffer, true)
            case .acceptsPendingOffer: (.declinesPendingOffer, false)
            case .fileDropBelow: (.fileKeepAtLeast, true)
            case .fileKeepAtLeast: (.fileDropBelow, false)
            case .visualAsk: (.visualAct, true)
            case .visualAct: (.visualAsk, false)
            case .islandAsk: (.islandAct, true)
            case .islandAct: (.islandAsk, false)
            case .aboutProjectAsk: (.aboutProjectAct, true)
            case .aboutProjectAct: (.aboutProjectAsk, false)
            case .walkIslandAsk: (.walkIslandAct, true)
            case .walkIslandAct: (.walkIslandAsk, false)
            case .runningTaskAsk: (.runningTaskAct, true)
            case .runningTaskAct: (.runningTaskAsk, false)
            case .stopsRunningTaskAsk: (.stopsRunningTask, true)
            case .stopsRunningTask: (.stopsRunningTaskAsk, false)
            case .browserAsk: (.browserAct, true)
            case .browserAct: (.browserAsk, false)
            case .agentStartsAsk: (.agentStartsAct, true)
            case .agentStartsAct: (.agentStartsAsk, false)
            case .askDrawLow: (.askDrawHigh, true)
            case .askDrawHigh: (.askDrawLow, false)
            case .workShareAsk: (.workShareAct, true)
            case .workShareAct: (.workShareAsk, false)
            default: nil
            }
        }

        public var storageKey: String { "devJev." + rawValue }
    }

    public static let step = 0.01

    public subscript(cut: Cut) -> Double {
        get { self[keyPath: cut.keyPath] }
        set { self[keyPath: cut.keyPath] = newValue }
    }

    /// Clamped to 0…1 and, for an ordered pair, at least `step` on its side of its partner.
    public func setting(_ cut: Cut, to value: Double) -> JevThresholds {
        var clamped = Swift.min(Swift.max(value, 0), 1)
        if let pair = cut.partner {
            let other = self[pair.cut]
            clamped = pair.isBelow ? Swift.min(clamped, other - Self.step) : Swift.max(clamped, other + Self.step)
        }
        var copy = self
        copy[cut] = (clamped * 100).rounded() / 100
        return copy
    }

    public var isOrdered: Bool {
        backgroundWorkOffer < backgroundWork && declinesPendingOffer < acceptsPendingOffer
            && fileDropBelow < fileKeepAtLeast
            && visualAsk < visualAct && islandAsk < islandAct && aboutProjectAsk < aboutProjectAct
            && walkIslandAsk < walkIslandAct && runningTaskAsk < runningTaskAct
            && stopsRunningTaskAsk < stopsRunningTask && browserAsk < browserAct
            && agentStartsAsk < agentStartsAct
            && askDrawLow < askDrawHigh
            && workShareAsk < workShareAct
            && loopEnoughAfter <= loopQuestionCap
    }

    public static let answerSizeRange: ClosedRange<Double> = 1...5

    public func settingAnswerSizeIslandFrom(_ value: Double) -> JevThresholds {
        var copy = self
        let clamped = Swift.min(Swift.max(value, Self.answerSizeRange.lowerBound), Self.answerSizeRange.upperBound)
        copy.answerSizeIslandFrom = (clamped * 10).rounded() / 10
        return copy
    }

    public static let oneReadingRange: ClosedRange<Double> = 0...3

    public func settingOneReadingAskBelow(_ value: Double) -> JevThresholds {
        var copy = self
        let clamped = Swift.min(Swift.max(value, Self.oneReadingRange.lowerBound), Self.oneReadingRange.upperBound)
        copy.oneReadingAskBelow = (clamped * 10).rounded() / 10
        return copy
    }

    public func settingBriefWaitSeconds(_ value: Double) -> JevThresholds {
        var copy = self
        let range = BriefReviewPolicy.waitRange
        copy.briefReview.waitSeconds = (Swift.min(Swift.max(value, range.lowerBound), range.upperBound) * 2).rounded() / 2
        return copy
    }

    public static let explainWayPiecesRange: ClosedRange<Double> = 1...3

    public func settingExplainWayMaxPieces(_ value: Double) -> JevThresholds {
        var copy = self
        let range = Self.explainWayPiecesRange
        copy.explainWayMaxPieces = Swift.min(Swift.max(value, range.lowerBound), range.upperBound).rounded()
        return copy
    }

    public static let caretWaitRange: ClosedRange<Double> = 0.5...3.0

    public func settingCaretWaitSeconds(_ value: Double) -> JevThresholds {
        var copy = self
        let range = Self.caretWaitRange
        copy.caretWaitSeconds = (Swift.min(Swift.max(value, range.lowerBound), range.upperBound) * 10).rounded() / 10
        return copy
    }

    public static let explanationNeedRange: ClosedRange<Double> = 0...4

    public func settingVisualExplanationNeed(_ value: Double) -> JevThresholds {
        var copy = self
        let range = Self.explanationNeedRange
        copy.visualExplanationNeed = (Swift.min(Swift.max(value, range.lowerBound), range.upperBound) * 10).rounded() / 10
        return copy
    }

    public static let pasteOpeningWaitDefault: Double = 4
    public static let pasteOpeningWaitRange: ClosedRange<Double> = 1...15

    public func settingPasteOpeningWaitSeconds(_ value: Double) -> JevThresholds {
        var copy = self
        let range = Self.pasteOpeningWaitRange
        copy.pasteOpeningWaitSeconds = (Swift.min(Swift.max(value, range.lowerBound), range.upperBound) * 2).rounded() / 2
        return copy
    }

    /// The question counts of a loop.
    public static let loopEnoughAfterRange: ClosedRange<Double> = 1...20
    public static let loopQuestionCapRange: ClosedRange<Double> = 1...20

    public func settingLoopEnoughAfter(_ value: Double) -> JevThresholds {
        var copy = self
        let range = Self.loopEnoughAfterRange
        copy.loopEnoughAfter = Swift.min(Swift.min(Swift.max(value, range.lowerBound), range.upperBound),
                                         loopQuestionCap).rounded()
        return copy
    }

    public func settingLoopQuestionCap(_ value: Double) -> JevThresholds {
        var copy = self
        let range = Self.loopQuestionCapRange
        copy.loopQuestionCap = Swift.max(Swift.min(Swift.max(value, range.lowerBound), range.upperBound),
                                         loopEnoughAfter).rounded()
        return copy
    }

    // MARK: - Storage

    public static let relevanceFloorKey = "devJev.relevanceFloor"
    public static let answerSizeIslandFromKey = "devJev.answerSizeIslandFrom"
    public static let oneReadingAskBelowKey = "devJev.oneReadingAskBelow"
    public static let briefWaitSecondsKey = "devJev.briefWaitSeconds"
    public static let caretWaitSecondsKey = "devJev.caretWaitSeconds"
    public static let explainWayMaxPiecesKey = "devJev.explainWayMaxPieces"
    public static let visualExplanationNeedKey = "devJev.visualExplanationNeed"
    public static let pasteOpeningWaitSecondsKey = "devJev.pasteOpeningWaitSeconds"
    public static let loopEnoughAfterKey = "devJev.loopEnoughAfter"
    public static let loopQuestionCapKey = "devJev.loopQuestionCap"

    public static var storageKeys: [String] {
        Cut.allCases.map(\.storageKey) + [relevanceFloorKey, answerSizeIslandFromKey, oneReadingAskBelowKey,
                                          briefWaitSecondsKey, caretWaitSecondsKey, explainWayMaxPiecesKey,
                                          visualExplanationNeedKey, pasteOpeningWaitSecondsKey,
                                          loopEnoughAfterKey, loopQuestionCapKey]
    }

    /// A missing or unreadable row is the shipped value; an empty floor row is no floor; a set breaking an ordered pair is ignored.
    public init(rows: [String: String]) {
        var thresholds = JevThresholds.shipped
        for cut in Cut.allCases {
            guard let raw = rows[cut.storageKey],
                  let value = Double(raw.trimmingCharacters(in: .whitespaces)), (0...1).contains(value)
            else { continue }
            thresholds[cut] = value
        }
        if let raw = rows[Self.relevanceFloorKey]?.trimmingCharacters(in: .whitespaces) {
            thresholds.relevanceFloor = Double(raw).map { Swift.min(Swift.max($0, 0), 1) }
        }
        if let raw = rows[Self.answerSizeIslandFromKey],
           let value = Double(raw.trimmingCharacters(in: .whitespaces)), Self.answerSizeRange.contains(value) {
            thresholds.answerSizeIslandFrom = value
        }
        if let raw = rows[Self.oneReadingAskBelowKey],
           let value = Double(raw.trimmingCharacters(in: .whitespaces)), Self.oneReadingRange.contains(value) {
            thresholds.oneReadingAskBelow = value
        }
        if let value = rows[Self.briefWaitSecondsKey].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
           BriefReviewPolicy.waitRange.contains(value) {
            thresholds.briefReview.waitSeconds = value
        }
        if let value = rows[Self.caretWaitSecondsKey].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
           Self.caretWaitRange.contains(value) {
            thresholds.caretWaitSeconds = value
        }
        if let value = rows[Self.explainWayMaxPiecesKey].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
           Self.explainWayPiecesRange.contains(value) {
            thresholds.explainWayMaxPieces = value.rounded()
        }
        if let value = rows[Self.visualExplanationNeedKey].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
           Self.explanationNeedRange.contains(value) {
            thresholds.visualExplanationNeed = value
        }
        if let value = rows[Self.pasteOpeningWaitSecondsKey].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
           Self.pasteOpeningWaitRange.contains(value) {
            thresholds.pasteOpeningWaitSeconds = value
        }
        if let value = rows[Self.loopEnoughAfterKey].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
           Self.loopEnoughAfterRange.contains(value) {
            thresholds.loopEnoughAfter = value.rounded()
        }
        if let value = rows[Self.loopQuestionCapKey].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
           Self.loopQuestionCapRange.contains(value) {
            thresholds.loopQuestionCap = value.rounded()
        }
        self = thresholds.isOrdered ? thresholds : .shipped
    }

    public var rows: [String: String] {
        var rows: [String: String] = [:]
        for cut in Cut.allCases { rows[cut.storageKey] = String(self[cut]) }
        rows[Self.relevanceFloorKey] = relevanceFloor.map { String($0) } ?? ""
        rows[Self.answerSizeIslandFromKey] = String(answerSizeIslandFrom)
        rows[Self.oneReadingAskBelowKey] = String(oneReadingAskBelow)
        rows[Self.briefWaitSecondsKey] = String(briefReview.waitSeconds)
        rows[Self.caretWaitSecondsKey] = String(caretWaitSeconds)
        rows[Self.explainWayMaxPiecesKey] = String(explainWayMaxPieces)
        rows[Self.visualExplanationNeedKey] = String(visualExplanationNeed)
        rows[Self.pasteOpeningWaitSecondsKey] = String(pasteOpeningWaitSeconds)
        rows[Self.loopEnoughAfterKey] = String(loopEnoughAfter)
        rows[Self.loopQuestionCapKey] = String(loopQuestionCap)
        return rows
    }
}
