import Foundation
import Base
import KnowledgeBase

extension Decide.Thresholds {
    /// Not carried: `shouldRespond` (no rule reads it) and the file and rerank cuts, which their callers read from `JevThresholds`. `unsureBand` has no default.
    public init(_ jev: JevThresholds, unsureBand: UnsureBandChoice) {
        self.init(requestIntelligible: jev.requestIntelligible,
                  choiceConfidenceFloor: jev.choiceConfidenceFloor,
                  needsWorkOffer: jev.backgroundWorkOffer,
                  needsWork: jev.backgroundWork,
                  taskSpecified: jev.taskSpecified,
                  continuesRunningTask: jev.continuesRunningTask,
                  stopsRunningTask: jev.stopsRunningTask,
                  explicitBackgroundAction: jev.explicitBackgroundAction,
                  acceptsPendingOffer: jev.acceptsPendingOffer,
                  declinesPendingOffer: jev.declinesPendingOffer,
                  collaborateOnBoard: jev.collaborateOnBoard,
                  answerSizeIslandFrom: jev.answerSizeIslandFrom,
                  needsBoardMemory: jev.needsBoardMemory,
                  caretWaitCap: jev.caretWaitSeconds,
                  unsureBand: unsureBand)
        wantsWalkCut = jev.wantsWalk
        walkSubjectCut = jev.walkSubject
        controlStopCut = jev.controlStop
        controlResizeCut = jev.controlResize
        controlServeCut = jev.controlServe
        browserAct = jev.browserAct
        browserAsk = jev.browserAsk
        agentStartsAct = jev.agentStartsAct
        agentStartsAsk = jev.agentStartsAsk
        brainstormApprove = jev.brainstormApprove
        loopAnswer = jev.loopAnswer
        loopSend = jev.loopSend
        loopWait = jev.loopWait
        loopEnoughCut = jev.loopEnough
        personActCut = jev.personAct
        brainstormDecidedCut = jev.brainstormDecided
        brainstormRequestAnsweredCut = jev.brainstormRequestAnswered
        loopEnoughAfter = Int(jev.loopEnoughAfter.rounded())
        loopQuestionCap = Int(jev.loopQuestionCap.rounded())
        stopsRunningTaskAsk = jev.stopsRunningTaskAsk
        subjectOnBoardCut = jev.subjectOnBoard
        islandGuessFloor = jev.islandGuess
        authorPassageCut = jev.authorPassage
        oneReadingAskBelow = jev.oneReadingAskBelow
        editPartConfidence = jev.editPartConfidence
        answerInContextCut = jev.answerInContext
        explainWayCostLine = jev.explainWayCost
        explainWayPlaceCut = jev.explainWayPlace
        explainWayFallbackCut = jev.explainWayFallback
        namedPictureCut = jev.namedPicture
        explainWayGate = jev.explainWayGate
        learnWhiteboardCut = jev.learnWhiteboard
        askDrawHigh = jev.askDrawHigh
        askDrawLow = jev.askDrawLow
        packFollowUpCut = jev.packFollowUp
        drawingSpeechReplyCut = jev.drawingSpeechReply
        frameAnswerSeeCut = jev.frameAnswerSee
        codeMapFirstCut = jev.codeMapFirst
        whichTaskCut = jev.whichTask
        changesProjectCut = jev.changesProject
        whichActionMargin = jev.whichActionMargin
        workShareAsk = jev.workShareAsk
        workShareAct = jev.workShareAct
        placeTieMargin = jev.placeTieMargin
        placeTieCeiling = jev.placeTieCeiling
        islandTieMargin = jev.islandTieMargin
        followUpFloor = jev.followUpFloor
        sameAnswerCut = jev.sameAnswer
        mockupFidelityCut = jev.mockupFidelity
        visualAct = jev.visualAct
        visualAsk = jev.visualAsk
        islandAct = jev.islandAct
        islandAsk = jev.islandAsk
        aboutProjectAct = jev.aboutProjectAct
        aboutProjectAsk = jev.aboutProjectAsk
        walkIslandAct = jev.walkIslandAct
        walkIslandAsk = jev.walkIslandAsk
        runningTaskAct = jev.runningTaskAct
        runningTaskAsk = jev.runningTaskAsk
        explainWayMaxPieces = Int(jev.explainWayMaxPieces.rounded())
        briefReview = jev.briefReview
        visualNeedsImagesCut = jev.visualNeedsImages
        visualExplanationNeedCut = jev.visualExplanationNeed
    }
}

extension Decide.BoardState {

    /// Lower-cased, spaces and hyphens as underscores, so a key an answerer rewrote still resolves.
    static func sameKey(_ boardKey: String, _ answered: String) -> Bool {
        boardKey == answered
            || VoiceTurnAnswers.normalisedChoice(boardKey) == VoiceTurnAnswers.normalisedChoice(answered)
    }

    public func place(key: String) -> Place? {
        places.first { Self.sameKey($0.key, key) }
    }

    public func openTask(key: String) -> OpenTask? {
        openTasks.first { Self.sameKey($0.key, key) }
    }

    /// `open_task` lists them beside open tasks, so words can be read as more for one of them.
    public var unsentBriefs: [EditableSurface] {
        editables.filter { $0.sendable && !$0.sent }
    }

    public static func briefKey(_ surface: SurfaceID) -> String {
        let id = surface.hasPrefix("doc-") ? surface.dropFirst(4) : Substring(surface)
        return "brief-" + id.prefix(8).lowercased()
    }

    public func unsentBrief(key: String) -> EditableSurface? {
        unsentBriefs.first { Self.sameKey(Self.briefKey($0.surface), key) }
    }

    public func walk(key: String, for person: Patch.Actor) -> Walk? {
        walks.walks(for: person).last { Self.sameKey($0.key, key) }
    }

    public func step(key: String, for person: Patch.Actor) -> Int? {
        lastShownWalk(for: person)?.steps.firstIndex { Self.sameKey($0.optionKey, key) }
    }
}
