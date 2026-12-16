import Base
import RuntimeCore
import Foundation
import VoiceTurn
import Whiteboard

@MainActor
public protocol LoopNarrationVoice: AnyObject {
    func announceIslandFrames(_ captions: [String], owner: String, onFrame: @escaping @Sendable (Int) -> Void,
                              onFinished: @escaping @Sendable () -> Void) async
    func speakIslandLine(_ spoken: String) async
    func cancelAnnouncements(owner: String) async
    func waitForSpeechPause(owner: String) async
    /// Returns once the staged turn's answer started and played out, so a resumed walk never moves before it is heard.
    func waitForAnswerHeard(owner: String) async -> (started: Bool, waitedMs: Int)
    /// The board's walk ended or stopped; announcements held for it are said at the next gap.
    func walkStopped() async
    func offerWaysDeeper(boardID: UUID, context: String) async
}

extension LoopNarrationVoice {
    public func walkStopped() async {}
    public func waitForAnswerHeard(owner: String) async -> (started: Bool, waitedMs: Int) {
        let began = Date()
        await waitForSpeechPause(owner: owner)
        return (false, Int(Date().timeIntervalSince(began) * 1000))
    }
    public func offerWaysDeeper(boardID: UUID, context: String) async {}
}

/// A loop island narrated by the voice: which loop, the pending press, and the generation frame callbacks check.
@MainActor
public final class LoopNarrator {
    public weak var voice: (any LoopNarrationVoice)?
    private let registry: CanvasCoordinatorRegistry

    /// Set on a speaker press; cleared when the loop is held.
    public private(set) var narratingLoop: (boardID: UUID, islandID: String, statementID: String, generation: UInt64, document: String?)? {
        didSet {
            if let old = oldValue, old.boardID != narratingLoop?.boardID {
                registry.coordinator(for: old.boardID)?.canvas.walkPlayingIsland = nil
            }
            if let now = narratingLoop {
                registry.coordinator(for: now.boardID)?.canvas.walkPlayingIsland = now.islandID
            }
        }
    }
    /// A press that claimed a generation but awaits the previous owner's cancel, so a scrub can
    /// cancel only it.
    private var pendingNarration: (boardID: UUID, islandID: String, statementID: String, generation: UInt64,
                                   document: String?, then: (@MainActor () -> Void)?, lastLoop: Bool, from: Int)?
    private var narrationGeneration: UInt64 = 0
    private let walkStall = WalkStallWatch()
    private var currentFrame = 0
    private var narratingThen: (@MainActor () -> Void)?
    /// A cut on the last frame of the last Loop, once shown, leaves the walk finished, not paused.
    private var narratingLastLoop = true
    private var narratingFrameCount = 0
    private var frameShown = false
    private var pausedWalk: (boardID: UUID, islandID: String, statementID: String, frame: Int,
                             then: (@MainActor () -> Void)?, lastLoop: Bool)?
    /// A walk that did not start because its island had no Loop; it starts when late material adds the Loops.
    private var missedWalk: (boardID: UUID, island: String, anchor: String?, turn: UUID?, at: Date,
                             offer: @MainActor () -> String?)?
    public static let missedWalkLimit: TimeInterval = 180
    private var pendingContrastUndo: [UUID: (alt: String?, ops: [DrawOperation])] = [:]
    /// Bumped on every walk step and speech cut, so a waiting walk stops when the person speaks.
    private var walkGeneration: UInt64 = 0
    private var activeWalk: (token: UInt64, boardID: UUID, island: String)?
    /// Until set, the walk is only queued.
    private var loopFoundToken: UInt64?

    struct WalkRequest {
        var token: UInt64
        var boardID: UUID
        var island: String
        var anchor: String?
        var scene: String?
        var subject: String?
        var offer: @MainActor () -> String?
    }
    private var queuedWalk: WalkRequest?
    /// A walk queued by a turn the person spoke over; the next turn on the same subject restarts it, any other drops it.
    private var parkedWalk: WalkRequest?

    private static func boardSubject(_ boardID: UUID) -> String? {
        PresentationSkillRegistry.shared.subject(board: boardID)
    }

    public var pausedWalkIsland: String? { pausedWalk?.islandID }

    public func isWalking(boardID: UUID) -> Bool {
        guard let active = activeWalk, active.token == walkGeneration, active.boardID == boardID else { return false }
        return !(pausedWalk != nil && narratingLoop == nil)
    }
    /// A walk whose Loop was found, or a queued walk of the same island, holds the board.
    public func blocksWalk(boardID: UUID, island: String) -> Bool {
        guard isWalking(boardID: boardID) else { return false }
        if loopFoundToken == walkGeneration { return true }
        return activeWalk?.island == island
    }
    private var framedBoards: Set<UUID> = []
    public private(set) var lastBargeInAt: Date?

    public typealias MakeDrawer = @MainActor (CanvasCoordinatorRegistry, UUID) -> CanvasDrawer
    private let makeDrawer: MakeDrawer

    public init(registry: CanvasCoordinatorRegistry,
                makeDrawer: @escaping MakeDrawer = { CanvasDrawer(registry: $0, boardID: $1, graph: NoCodeGraph()) }) {
        self.registry = registry
        self.makeDrawer = makeDrawer
    }

    /// A pending research request does not follow the speech tail: the tool call already made it real.
    public func speechCut(_ reason: LoopIsland.HoldReason) {
        if reason == .bargeIn { self.lastBargeInAt = Date() }
        if let loop = narratingLoop {
            notePaused(loop.boardID, loop.islandID, loop.statementID, reason: reason == .bargeIn ? "barge-in" : "stopped")
        }
        if let queued = queuedWalk, queued.token == walkGeneration {
            queuedWalk = nil
            if reason == .bargeIn {
                parkedWalk = queued
                Trace.line("walk parked island=\(queued.island) subject=\(queued.subject ?? "none")"
                           + " reason=barge-in before the walk started")
            } else {
                TraceEvents.decision("walk_skipped", ["reason": .string("speech_before_start")])
                Trace.line("walk dropped island=\(queued.island) reason=speech \(reason) before the walk started")
            }
        }
        walkGeneration &+= 1
        self.narrationGeneration &+= 1
        Task { @MainActor in
            await self.holdNarratedLoop(reason: reason)
        }
    }

    public func islandAction(boardID: UUID, islandID: String, action: IslandAction) -> Bool {
        // Cancel the matching narration before a queued frame callback can move it again.
        if action.actionType == IslandAction.holdLoopType || action.actionType == IslandAction.stopLineType {
            if action.actionType == IslandAction.stopLineType {
                Trace.line("island stop_line id=\(islandID) statement=\(LoopIsland.statementID(from: action.paramsJSON) ?? "none")")
            }
            let statementID = LoopIsland.statementID(from: action.paramsJSON)
            if let statementID {
                let matchesActive = narratingLoop.map {
                    LoopIsland.matchesNarration(
                        boardID: boardID, islandID: islandID, statementID: statementID,
                        narrationBoardID: $0.boardID, narrationIslandID: $0.islandID,
                        narrationStatementID: $0.statementID)
                } ?? false
                let matchesPending = pendingNarration.map {
                    LoopIsland.matchesNarration(
                        boardID: boardID, islandID: islandID, statementID: statementID,
                        narrationBoardID: $0.boardID, narrationIslandID: $0.islandID,
                        narrationStatementID: $0.statementID)
                } ?? false
                // Scrubbing loop B while A speaks must not advance the global generation and freeze A.
                guard matchesActive || matchesPending else { return true }
                if matchesActive, action.actionType == IslandAction.stopLineType {
                    notePaused(boardID, islandID, statementID, reason: "pause")
                }
                narrationGeneration &+= 1
                if matchesPending { pendingNarration = nil }
                if let active = narratingLoop, matchesActive {
                    let generation = active.generation
                    Task {
                        await self.holdNarratedLoop(reason: .speechStopped,
                                                     islandID: islandID, statementID: statementID,
                                                     generation: generation)
                    }
                }
            }
            return true
        }
        if action.actionType == IslandAction.speakLineType {
            // One utterance per frame; the loop moves to frame n as caption n starts.
            if let (statementID, captions) = LoopIsland.captions(from: action.paramsJSON) {
                Trace.line("island speak_line id=\(islandID) frames=\(captions.count)")
                // Resume continues from the host's paused frame, whatever frame the page sends.
                var then: (@MainActor () -> Void)?
                var lastLoop = true
                var spoken = captions
                if let paused = pausedWalk, paused.boardID == boardID, paused.islandID == islandID,
                   paused.statementID == statementID {
                    then = paused.then
                    lastLoop = paused.lastLoop
                    pausedWalk = nil
                    let pageFrom = captions.firstIndex { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? 0
                    let current = registry.coordinator(for: boardID)?.document[islandID]?.island?.document?.text
                    let fresh = current.flatMap { Self.walkCaptions(ofLoop: statementID, in: $0, island: islandID) }
                        ?? captions
                    let from = Self.resumeFrame(paused.frame, count: fresh.count, island: islandID)
                    spoken = fresh.enumerated().map { $0.offset < from ? "" : $0.element }
                    Trace.line("walk resumed id=\(islandID) statement=\(statementID) frame=\(from + 1)"
                               + " page_frame=\(pageFrom + 1) captions=\(fresh == captions ? "page" : "island")")
                }
                narrate(boardID: boardID, islandID: islandID, statementID: statementID, captions: spoken, then: then,
                        lastLoop: lastLoop)
                return true
            }
            // No captions: a plain island; its one held sentence goes through `CompletionAnnouncer`.
            let spoken = registry.coordinator(for: boardID)?
                .document[islandID]?.island?.document?.spoken ?? ""
            Trace.line("island speak_line id=\(islandID) bytes=\(spoken.utf8.count)")
            if !spoken.isEmpty {
                Task { await self.voice?.speakIslandLine(spoken) }
            }
            return true
        }
        return false
    }

    public var lightSketch: (@MainActor (_ boardID: UUID, _ ids: [String]) -> Void)?

    /// Ids come from the plan by frame index, not the author's Frame, so a freely worded frame still lights the right node.
    public static func sketchLights(skill: PresentationSkill, planJSON: String, document: String,
                                     statementID: String, frame: Int) -> [String] {
        guard let slot = skill.presentation.visuals.first(where: { slot in
            slot.lightsSketch && slot.surface == .island
                && slot.section.flatMap { AppBoardStateProvider.sectionLoop($0, in: document) } == statementID
        }) else { return [] }
        guard let plan = (try? JSONSerialization.jsonObject(with: Data(planJSON.utf8))) as? [String: Any],
              let frames = (plan[slot.field] as? [String: Any])?["frames"] as? [[String: Any]],
              frames.indices.contains(frame), let lights = frames[frame]["lights"] as? String else { return [] }
        return litIDs(lights)
    }

    public static func litIDs(_ lights: String) -> [String] {
        let text = lights.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let ends = text.split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard ends.count == 2 else { return [text] }
        return [ends[0], ends[1], DrawPlanner.edgeID(from: ends[0], to: ends[1])]
    }

    func sketchLights(boardID: UUID, islandID: String, statementID: String, frame: Int, document: String?) -> [String] {
        guard let document, let held = GeneralPlanStore.shared.plan(island: islandID),
              let skill = PresentationSkillRegistry.shared.skill(held.skillID),
              skill.presentation.visuals.contains(where: \.lightsSketch) else { return [] }
        return Self.sketchLights(skill: skill, planJSON: held.json, document: document,
                                 statementID: statementID, frame: frame)
    }

    public func narrate(boardID: UUID, islandID: String, statementID: String, captions: [String],
                         then: (@MainActor () -> Void)? = nil, lastLoop: Bool = true) {
        let registry = registry
        if let first = captions.first, !first.trimmingCharacters(in: .whitespaces).isEmpty {
            WalkCaptionLedger.shared.forget(owner: islandID)
        }
        // Claim the generation before scheduling: of two rapid presses only the latest may start.
        narrationGeneration &+= 1
        let generation = narrationGeneration
        let pendingDocument = registry.coordinator(for: boardID)?.document[islandID]?.island?.document?.text
        let firstSaid = captions.firstIndex { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? 0
        pendingNarration = (boardID, islandID, statementID, generation, pendingDocument, then, lastLoop, firstSaid)
        // The hold's cancel and the first utterance run in one task: a same-island cancel landing later would cut the new run.
        Task {
            guard self.narrationGeneration == generation else { return }
            await self.holdNarratedLoop(reason: .replaced)
            guard self.narrationGeneration == generation else { return }
            // Set before the first utterance is enqueued: the person can talk over the beat.
            let kept = self.pendingNarration?.generation == generation ? self.pendingNarration?.document : nil
            let document = kept ?? pendingDocument
            self.narratingLoop = (boardID, islandID, statementID, generation, document)
            self.narratingThen = then
            self.narratingLastLoop = lastLoop
            self.narratingFrameCount = captions.count
            self.frameShown = false
            // A pause during the leading beat keeps this frame, not frame 1.
            self.currentFrame = captions.firstIndex { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? 0
            Trace.line("walk state=playing island=\(islandID) statement=\(statementID)"
                       + " step=\(self.currentFrame + 1)/\(captions.count) reason=narration started")
            let walkStall = self.walkStall
            let walkName = "\(islandID)/\(statementID)"
            let expected: @Sendable (Int) -> TimeInterval = { index in
                captions.indices.contains(index) ? Double(captions[index].count) / 15 : 0
            }
            walkStall.advance(walk: walkName, step: self.currentFrame, total: captions.count, phase: "frame",
                              expected: expected(self.currentFrame))
            if self.pendingNarration?.generation == generation {
                self.pendingNarration = nil
            }
            // Frame marks clear before the first `setFrame`.
            if let coordinator = registry.coordinator(for: boardID) {
                if let lapsed = coordinator.walkFrame, !lapsed.ended {
                    Trace.line("frame target lapsed island=\(lapsed.islandID) frame=\(lapsed.frame + 1) reason=resumed")
                }
                coordinator.walkFrame = nil
                coordinator.clearFrameMarks(island: islandID, statement: statementID, reason: "walk resumed")
            }
            await self.voice?.announceIslandFrames(
                captions, owner: islandID,
                onFrame: { index in
                    Task { @MainActor in
                        guard LoopIsland.acceptsCallback(
                            activeGeneration: self.narratingLoop?.generation, callbackGeneration: generation
                        ), self.narrationGeneration == generation else { return }
                        self.currentFrame = index
                        self.frameShown = true
                        walkStall.advance(walk: walkName, step: index, total: captions.count, phase: "frame",
                                          expected: expected(index))
                        registry.coordinator(for: boardID)?.hosts
                            .existingHost(for: islandID)?
                            .send(.setFrame(statementID: statementID, index: index))
                        // `lag_ms`: caption audio start to frame sent; `wait_ms`: caption queued to its start.
                        TraceEvents.decision("walk_frame_played", ["n": .int(index + 1), "of": .int(captions.count),
                                                                   "by": .string("island")])
                        if let start = WalkCaptionLedger.shared.takeStart(owner: islandID, frame: index) {
                            let lag = Int(Date().timeIntervalSince(start.at) * 1_000)
                            Trace.line("walk frame synced frame=\(index + 1) wait_ms=\(start.waitMs) lag_ms=\(lag)"
                                       + " island=\(islandID) statement=\(statementID)")
                        } else {
                            Trace.line("walk frame synced frame=\(index + 1) wait_ms=unknown lag_ms=unknown"
                                       + " island=\(islandID) statement=\(statementID)")
                        }
                        // The island keeps the camera; the sketch lights in its own panel.
                        let lit = self.sketchLights(boardID: boardID, islandID: islandID, statementID: statementID,
                                                    frame: index, document: document)
                        if !lit.isEmpty {
                            if let light = self.lightSketch { light(boardID, lit) }
                            else { registry.coordinator(for: boardID)?.lightSketch(lit) }
                        }
                    }
                },
                onFinished: { [weak self] in
                    // With `narrated: true` the page's timer no longer clears `playing`, so this ends it.
                    Task { @MainActor in
                        let ranToEnd = self?.narratingLoop?.generation == generation
                            && self?.narrationGeneration == generation
                        // A walk that ran to its end is finished, not paused: the board keeps no walk frame for it.
                        if ranToEnd, let self, let coordinator = registry.coordinator(for: boardID) {
                            coordinator.walkFrame = nil
                            Trace.line("walk finished island=\(islandID) statement=\(statementID)"
                                       + " frame=\(self.currentFrame + 1)/\(captions.count) paused_walk=none")
                            Trace.line("walk state=finished island=\(islandID) statement=\(statementID)"
                                       + " step=\(self.currentFrame + 1)/\(captions.count) reason=played to the end")
                        }
                        await self?.holdNarratedLoop(
                            reason: .narrationEnded,
                            islandID: islandID, statementID: statementID, generation: generation)
                        if ranToEnd { then?() }
                    }
                }
            )
        }
    }

    /// Holds a narrated loop on its frame. `async` so the cancel is ordered before a new start on
    /// the same owner.
    public func holdNarratedLoop(
        reason: LoopIsland.HoldReason, islandID: String? = nil, statementID: String? = nil, generation: UInt64? = nil
    ) async {
        guard let loop = narratingLoop else { return }
        if let islandID, islandID != loop.islandID { return }
        if let statementID, statementID != loop.statementID { return }
        if let generation, generation != loop.generation { return }
        narratingLoop = nil
        narratingThen = nil
        walkStall.end()
        Trace.line(
            "island loop held id=\(loop.islandID) statement=\(loop.statementID) reason=\(reason)")
        await voice?.cancelAnnouncements(owner: loop.islandID)
        let coordinator = registry.coordinator(for: loop.boardID)
        coordinator?.hosts.existingHost(for: loop.islandID)?
            .send(.holdLoop(statementID: loop.statementID))
        if reason.anchorsHeldBlock {
            coordinator?.select(islandID: loop.islandID, blockID: loop.statementID)
        }
    }

    /// Holds a loop narrating on another board and drops a pending press there.
    public func boardLeft(onScreen: UUID?) async {
        for boardID in framedBoards where boardID != onScreen {
            if let coordinator = registry.coordinator(for: boardID) {
                coordinator.walkFrame = nil
                coordinator.clearFrameMarks(reason: "board left")
            }
            framedBoards.remove(boardID)
        }
        if let pending = pendingNarration, pending.boardID != onScreen {
            narrationGeneration &+= 1
            pendingNarration = nil
            Trace.line("island loop pending dropped id=\(pending.islandID) reason=board-left")
        }
        guard let loop = narratingLoop, loop.boardID != onScreen else { return }
        await holdNarratedLoop(reason: .speechStopped, islandID: loop.islandID,
                               statementID: loop.statementID, generation: loop.generation)
    }

    // MARK: - The walk step of a turn plan

    public static let walkIslandWait: TimeInterval = 30
    /// Gives up `writtenNoLoopGrace` after the island is written with no Loop, unless a deep run still writes the section.
    nonisolated static func givesUpWithNoLoop(writtenFor: TimeInterval?, stillComing: () -> Bool) -> Bool {
        guard let writtenFor, writtenFor >= writtenNoLoopGrace else { return false }
        return !stillComing()
    }

    /// Grace for a second revision landing just after the first.
    nonisolated public static let writtenNoLoopGrace: TimeInterval = 2
    /// The architecture deep run takes about a minute.
    public static let deepWalkWait: TimeInterval = 180

    nonisolated public static func walkStillComing(islands: [String], anchor: String?) -> Bool {
        for id in islands {
            guard let plan = GeneralPlanStore.shared.plan(island: id), plan.runID != nil,
                  let skill = PresentationSkillRegistry.shared.skill(plan.skillID) else { continue }
            let anchors = anchor.map { [$0] } ?? Array(Set(skill.presentation.fields.values))
            let fields = skill.presentation.fields.filter { anchors.contains($0.value) }.keys
            if fields.contains(where: { plan.fieldStatus[$0] == .checking }) { return true }
        }
        return false
    }
    public static let walkCameraWait: TimeInterval = 3

    /// The reason `AppPlanStaging` gives when a later plan of the turn no longer walks.
    nonisolated public static let supersededWalkReason = "final plan dropped the walk"

    /// Drops a walk that is queued and not yet playing; a paused or playing walk is untouched.
    public func dropQueuedWalk(boardID: UUID) {
        guard narratingLoop?.boardID != boardID, let active = activeWalk, active.boardID == boardID,
              active.token == walkGeneration else { return }
        TraceEvents.decision("walk_skipped", ["reason": .string("superseded")])
        Trace.line("walk dropped island=\(active.island) reason=\(Self.supersededWalkReason)")
        activeWalk = nil
        if queuedWalk?.boardID == boardID { queuedWalk = nil }
        walkGeneration &+= 1
    }

    public func forget(boardID: UUID) {
        stopWalk(boardID: boardID, reason: "board clear")
        pendingContrastUndo[boardID] = nil
    }

    public func stopWalk(boardID: UUID, reason: String) {
        let queued = activeWalk.map { $0.boardID == boardID && $0.token == walkGeneration } ?? false
        let playing = narratingLoop?.boardID == boardID
        let paused = pausedWalk?.boardID == boardID
        Trace.line("walk stopped board=\(boardID.uuidString.prefix(8)) reason=\(reason) queued=\(queued)"
                   + " playing=\(playing) paused=\(paused)")
        if queued || playing { TurnLedger.mark(TurnLedger.latest, "walk", .cancelled, reason: "stopped: \(reason)") }
        if activeWalk?.boardID == boardID { activeWalk = nil }
        if paused { pausedWalk = nil }
        if missedWalk?.boardID == boardID { missedWalk = nil }
        if let coordinator = registry.coordinator(for: boardID) {
            coordinator.walkFrame = nil
            coordinator.clearFrameMarks(reason: "walk stopped")
        }
        Task { await self.voice?.walkStopped() }
        if queuedWalk?.boardID == boardID { queuedWalk = nil }
        if let parked = parkedWalk, parked.boardID == boardID {
            parkedWalk = nil
            Trace.line("walk dropped island=\(parked.island) reason=walk stopped (\(reason)) while parked")
        }
        guard queued || playing else { return }
        walkGeneration &+= 1
        if playing {
            narrationGeneration &+= 1
            Task { await self.holdNarratedLoop(reason: .speechStopped) }
        }
    }

    /// Starts a walk that missed its Loop once late material adds Loops to `island`. Returns `yes`, `already` or `no` + reason.
    public func walkAfterLateMaterial(boardID: UUID, island: String) -> String {
        if isWalking(boardID: boardID) { return "already" }
        let skills = PresentationSkillRegistry.shared
        guard let missed = missedWalk, missed.boardID == boardID,
              missed.island == island || skills.walkIsland(missed.island) == island else {
            return "no reason=no walk was missed on this island"
        }
        missedWalk = nil
        guard Date().timeIntervalSince(missed.at) < Self.missedWalkLimit else {
            return "no reason=the missed walk is too old"
        }
        guard missed.turn == TurnLedger.latest else { return "no reason=a newer turn began" }
        Trace.line("walk after late material island=\(island) anchor=\(missed.anchor ?? "none")"
                   + " missed_ms=\(Int(Date().timeIntervalSince(missed.at) * 1000))")
        walk(boardID: boardID, island: island, anchor: missed.anchor, offer: missed.offer)
        return "yes"
    }

    public func walk(boardID: UUID, island: String, anchor: String?, scene: String? = nil, continues: Bool = false,
                      startsOver: Bool = false, offer: @escaping @MainActor () -> String?) {
        if let earlier = queuedWalk, earlier.token == walkGeneration {
            Trace.line("walk dropped island=\(earlier.island) reason=a newer walk was queued on \(island)")
        }
        if missedWalk?.boardID == boardID { missedWalk = nil }
        if let parked = parkedWalk, parked.boardID == boardID {
            parkedWalk = nil
            Trace.line("walk dropped island=\(parked.island) reason=a newer walk was queued on \(island)")
        }
        walkGeneration &+= 1
        let token = walkGeneration
        activeWalk = (token, boardID, island)
        let subject = Self.boardSubject(boardID)
        queuedWalk = WalkRequest(token: token, boardID: boardID, island: island, anchor: anchor, scene: scene,
                                 subject: subject, offer: offer)
        let registry = registry
        let started = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        func loopsOnBoard() -> (island: String, walks: [(statement: String, captions: [String])])? {
            // A turn that minted no island because the skill's island is still being written walks that island.
            let walked = PresentationSkillRegistry.shared.walkIsland(island)
            guard let text = registry.coordinator(for: boardID)?.document[walked]?.island?.document?.text,
                  !text.isEmpty else { return nil }
            var statements: [String] = []
            if let anchor {
                statements = AppBoardStateProvider.blockLoops(anchor, in: text)
                if statements.isEmpty, let first = AppBoardStateProvider.sectionLoop(anchor, in: text) {
                    statements = [first]
                }
            } else if let first = Self.firstLoop(in: text) {
                statements = [first]
            }
            // A Loop in a Variants brings its partners (Before, After), in order.
            let paired = Self.pairedLoops(statements, in: text)
            if paired != statements {
                Trace.line("walk paired island=\(walked) asked=\(statements.joined(separator: ","))"
                           + " walks=\(paired.joined(separator: ",")) reason=before and after of one change")
                statements = paired
            }
            let walks = statements.compactMap { statement -> (statement: String, captions: [String])? in
                guard let captions = Self.walkCaptions(ofLoop: statement, in: text, island: walked),
                      captions.contains(where: { !$0.isEmpty }) else { return nil }
                return (statement, captions)
            }
            if walks.isEmpty { return nil }
            return (island: walked, walks: walks)
        }
        func sayOffer(_ why: String, walked: String?, loops: [String] = []) {
            // The walk ends on its own closing line; the offer is held so "yes" acts on it.
            let held = offer()?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let walked, !loops.isEmpty,
               let text = registry.coordinator(for: boardID)?.document[walked]?.island?.document?.text,
               let outro = Self.walkOutro(island: walked, loops: loops, in: text, heldOffer: held) {
                Trace.line("walk outro said island=\(walked) reason=\(outro.reason ? "yes" : "no")"
                           + " takeaway=\(outro.takeaway ? "yes" : "no") offers=\(outro.offers.joined(separator: ","))"
                           + " by=\(outro.offerContext == nil ? "island" : "voice") chars=\(outro.line.count) after=\(why)")
                if outro.line.isEmpty, outro.offerContext == nil {
                    return
                }
                PresentationSkillRegistry.shared.noteWalkOfferSpoken(outro.line, island: walked)
                if let context = outro.offerContext {
                    Trace.line("walk outro offer asked of the voice board=\(boardID.uuidString.prefix(8))"
                               + " island=\(walked) ways=\(outro.offers.joined(separator: ","))")
                    Task { await self.voice?.offerWaysDeeper(boardID: boardID, context: context) }
                } else {
                    Task { await self.voice?.speakIslandLine(outro.line) }
                }
                return
            }
            guard let line = held, !line.isEmpty else {
                if let walked, let ways = Self.waysDeeper(island: walked) {
                    Trace.line("walk offer asked of the voice board=\(boardID.uuidString.prefix(8)) after=\(why)"
                               + " island=\(walked)")
                    PresentationSkillRegistry.shared.noteWalkOfferSpoken(ways.line, island: walked)
                    Task { await self.voice?.offerWaysDeeper(boardID: boardID, context: ways.context) }
                }
                return
            }
            Trace.line("walk offer spoken board=\(boardID.uuidString.prefix(8)) after=\(why) chars=\(line.count)")
            if let held = walked ?? PresentationSkillRegistry.shared.skillIsland(board: boardID) {
                PresentationSkillRegistry.shared.noteWalkOfferSpoken(line, island: held)
            }
            Task { await self.voice?.speakIslandLine(line) }
        }
        func show(_ part: String, on surface: String) -> Bool {
            registry.coordinator(for: boardID)?.showRequested(Address(surface: surface, part: part)) ?? false
        }
        Trace.line("walk step queued island=\(island) anchor=\(anchor ?? "none") subject=\(subject ?? "none")")
        TurnLedger.mark(TurnLedger.latest, "walk", .queued, fields: ["island": island, "by": "island"])
        Task { @MainActor [weak self] in
            // 1. The Loop on the board, fully written.
            var found = loopsOnBoard()
            let walkRegistry = self?.registry
            var waitedForDeepRun = false
            var writtenAt: Date?
            @MainActor func pending() -> Bool {
                let waited = Date().timeIntervalSince(started)
                let document = walkRegistry?.coordinator(for: boardID)?.document[island]?.island?.document
                let unwritten = document == nil || document?.status == .streaming
                // A late plan that adds Loops marks the walked island as being written too.
                let skills = PresentationSkillRegistry.shared
                let writing = skills.isWriting(island) || skills.isWriting(skills.walkIsland(island))
                // Once the island is written and nobody writes the section, the walk gives up after a short grace.
                writtenAt = (unwritten || writing) ? nil : (writtenAt ?? Date())
                var written = [island]
                if let skill = skills.skillIsland(board: boardID) { written.append(skill) }
                if Self.givesUpWithNoLoop(writtenFor: writtenAt.map { Date().timeIntervalSince($0) },
                                          stillComing: { Self.walkStillComing(islands: written, anchor: anchor) }) {
                    Trace.line("walk gives up island=\(island) reason=island written with no loop ms=\(ms())")
                    return false
                }
                if waited < Self.walkIslandWait { return true }
                if waited < 240 && (writing || unwritten) { return true }
                guard waited < Self.deepWalkWait else { return false }
                var islands = [island]
                if let skill = PresentationSkillRegistry.shared.skillIsland(board: boardID) { islands.append(skill) }
                let coming = Self.walkStillComing(islands: islands, anchor: anchor)
                if coming, !waitedForDeepRun {
                    waitedForDeepRun = true
                    Trace.line("walk waits for the deep run island=\(island) anchor=\(anchor ?? "none") ms=\(ms())")
                }
                return coming
            }
            while found == nil, pending() {
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, self.walkGeneration == token else { return }
                found = loopsOnBoard()
            }
            guard let self, self.walkGeneration == token else { return }
            if let found {
                self.loopFoundToken = token
                _ = PresentationSkillRegistry.shared.takeWalkCutReply(walking: island)
                _ = PresentationSkillRegistry.shared.takeWalkCutReply(walking: found.island)
            }
            guard let found else {
                Trace.line("walk not started island=\(island) reason=no loop ms=\(ms())")
                TurnLedger.mark(TurnLedger.latest, "walk", .failed, reason: "not_started_no_loop")
                // The reply was cut to one line for this walk; with no walk, the rest is said.
                let skills = PresentationSkillRegistry.shared
                if let held = skills.takeWalkCutReply(walking: island)
                    ?? skills.takeWalkCutReply(walking: skills.walkIsland(island)), !held.text.isEmpty {
                    if held.stillCurrent(latestTurn: TurnLedger.latest, lastBargeIn: self.lastBargeInAt) {
                        Trace.line("walk not started: cut reply said island=\(island) chars=\(held.text.count)")
                        Task { await self.voice?.speakIslandLine(held.text) }
                    } else {
                        Trace.line("walk not started: cut reply dropped island=\(island)"
                                   + " reason=a newer turn or the person spoke")
                    }
                }
                self.activeWalk = nil
                if self.queuedWalk?.token == token { self.queuedWalk = nil }
                // The walk a question paused does not go on by itself; Bicycle asks.
                if Self.isAnswerSection(anchor), let paused = self.pausedWalk, paused.boardID == boardID,
                   Self.resumesAfterAnswer(island: paused.islandID) {
                    self.askToContinue(boardID: boardID, reason: "the answer's section has no loop")
                    return
                }
                // The plan with the Loops can land later; keep the walk so it can start then.
                self.missedWalk = (boardID, PresentationSkillRegistry.shared.walkIsland(island), anchor,
                                   TurnLedger.latest, Date(), offer)
                self.landAfterOpeningWalk(boardID: boardID, island: island, anchor: anchor, why: "no loop")
                sayOffer("no walk", walked: nil)
                Task { await self.voice?.walkStopped() }
                return
            }
            if found.island != island {
                Trace.line("walk moved island=\(island) to=\(found.island) reason=the plan's island was not minted;"
                           + " the skill island is still being written ms=\(ms())")
            }
            // On a gist turn the scene is its own line said by the walk; otherwise the reply tells it and the view moves now.
            var sceneWaits = false
            if let scene {
                let text = registry.coordinator(for: boardID)?.document[found.island]?.island?.document?.text ?? ""
                if AppBoardStateProvider.sectionParts(text)[scene] == nil {
                    Trace.line("walk scene not shown island=\(found.island) anchor=\(scene) reason=section not drawn")
                } else if await self.sceneIsOwnLine(walking: island, token: token, since: started) {
                    sceneWaits = true
                    Trace.line("walk scene waits island=\(found.island) anchor=\(scene) for=the scene line ms=\(ms())")
                } else {
                    let shown = show(scene, on: found.island)
                    Trace.line("walk scene shown island=\(found.island) anchor=\(scene) moved=\(shown)"
                               + " at=reply (the reply tells the scene) ms=\(ms())")
                }
            }
            // 2. The voice's reply has played.
            await self.voice?.waitForSpeechPause(owner: found.island)
            guard self.walkGeneration == token else {
                Trace.line("walk not started island=\(found.island) reason=cut before it started ms=\(ms())")
                TurnLedger.mark(TurnLedger.latest, "walk", .cancelled, reason: "cut_before_it_started")
                return
            }
            if self.queuedWalk?.token == token { self.queuedWalk = nil }
            // 2a. The scene line and lead-in; the view moves to `#experience` when it starts.
            if sceneWaits, let scene {
                let prelude = PresentationSkillRegistry.shared.takeWalkPrelude(walking: island)
                    ?? PresentationSkillRegistry.shared.takeWalkPrelude(walking: found.island) ?? []
                if prelude.isEmpty {
                    Trace.line("walk scene not shown island=\(found.island) anchor=\(scene) reason=no scene line in"
                               + " the reply")
                } else {
                    let surface = found.island
                    let sceneChars = prelude[0].count
                    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                        Task { @MainActor in
                            await self.voice?.announceIslandFrames(
                                prelude, owner: surface,
                                onFrame: { index in
                                    guard index == 0 else { return }
                                    Task { @MainActor in
                                        guard self.walkGeneration == token else { return }
                                        let shown = registry.coordinator(for: boardID)?
                                            .showRequested(Address(surface: surface, part: scene)) ?? false
                                        let at = Int(Date().timeIntervalSince(started) * 1000)
                                        Trace.line("walk scene shown island=\(surface) anchor=\(scene) moved=\(shown)"
                                                   + " at=scene line started line=1 chars=\(sceneChars) ms=\(at)")
                                    }
                                },
                                onFinished: { done.resume() })
                        }
                    }
                    guard self.walkGeneration == token else {
                        Trace.line("walk not started island=\(found.island) reason=cut during the scene ms=\(ms())")
                        TurnLedger.mark(TurnLedger.latest, "walk", .cancelled, reason: "cut_during_the_scene")
                        return
                    }
                }
            }
            // 3. The camera on the Loop, settled.
            let cameraStarted = Date()
            if let coordinator = registry.coordinator(for: boardID) {
                let address = Address(surface: found.island, part: anchor)
                if !coordinator.showRequested(address, reason: "walk") {
                    coordinator.showRequested(Address(surface: found.island), reason: "walk")
                }
                while coordinator.canvas.glideTarget != nil,
                      Date().timeIntervalSince(cameraStarted) < Self.walkCameraWait {
                    try? await Task.sleep(for: .milliseconds(30))
                }
                // The page scrolls to the section in its own frame.
                try? await Task.sleep(for: .milliseconds(200))
            }
            Trace.line("walk camera settled ms=\(Int(Date().timeIntervalSince(cameraStarted) * 1000))"
                       + " island=\(found.island) anchor=\(anchor ?? "none")")
            guard self.walkGeneration == token else { return }
            // Each Loop, frame by frame, then the offer. Captions are read now so a rewrite during
            // the reply plays.
            let walks = loopsOnBoard()?.walks ?? found.walks
            let refreshed = walks.map(\.captions) != found.walks.map(\.captions)
            TurnLedger.mark(TurnLedger.latest, "walk", .started, fields: ["loops": String(walks.count)])
            Trace.line("walk started island=\(found.island) loops=\(walks.map(\.statement).joined(separator: ","))"
                       + " frames=\(walks.map { String($0.captions.count) }.joined(separator: "+")) ms=\(ms())"
                       + " captions=\(refreshed ? "refreshed" : "as found")")
            // A paused walk continues from its frame when the turn asks to continue; "again" or other Loops start at frame 1.
            var startLoop = 0
            var startFrame = 0
            var resumesPausedAfter = false
            // A walk of the same Loop continues from the paused frame unless the turn asks to start over.
            if let paused = self.pausedWalk, paused.boardID == boardID {
                if !startsOver, paused.islandID == found.island,
                   continues || Self.resumesAfterAnswer(island: found.island),
                   let index = walks.firstIndex(where: { $0.statement == paused.statementID }) {
                    startLoop = index
                    startFrame = paused.frame
                    Trace.line("walk resumes island=\(found.island) statement=\(paused.statementID)"
                               + " frame=\(paused.frame + 1) reason=paused by a question"
                               + " then=\(walks.dropFirst(index + 1).map(\.statement).joined(separator: ","))")
                } else if !startsOver, Self.isAnswerSection(anchor), Self.resumesAfterAnswer(island: paused.islandID) {
                    resumesPausedAfter = true
                    Trace.line("walk paused kept island=\(paused.islandID) statement=\(paused.statementID)"
                               + " frame=\(paused.frame + 1) reason=resumes after the answer's walk"
                               + " section=\(anchor ?? "none")")
                } else {
                    Trace.line("walk paused dropped island=\(paused.islandID) statement=\(paused.statementID)"
                               + " reason=\(startsOver ? "the turn starts the walk over" : "the walk is of other loops")")
                }
                if !resumesPausedAfter { self.pausedWalk = nil }
            }
            // The island can still be written when the walk starts; after the last Loop, unplayed Loops of the section play.
            let more: @MainActor () -> [(statement: String, captions: [String])] = {
                guard let now = loopsOnBoard(), now.island == found.island else { return [] }
                return now.walks
            }
            self.playWalks(walks, from: startLoop, firstFrame: startFrame, boardID: boardID,
                           islandID: found.island, more: more) { [weak self] played in
                if self?.activeWalk?.token == token { self?.activeWalk = nil }
                // After the answer's walk, Bicycle asks before the paused walk goes on.
                if resumesPausedAfter, let self, let paused = self.pausedWalk, paused.boardID == boardID {
                    self.askToContinue(boardID: boardID, reason: "after the answer's walk")
                    return
                }
                self?.landAfterOpeningWalk(boardID: boardID, island: found.island, anchor: anchor, why: "last frame")
                sayOffer("last frame", walked: found.island, loops: played)
                Task { await self?.voice?.walkStopped() }
            }
        }
    }

    /// An opening walk owns the view; when it ends the view moves to the pack's `lands_on`.
    func landAfterOpeningWalk(boardID: UUID, island: String, anchor: String?, why: String) {
        let skills = PresentationSkillRegistry.shared
        let walked = skills.walkIsland(island)
        guard let anchor, let id = skills.islandSkill(walked) ?? skills.islandSkill(island),
              let skill = skills.skill(id), skill.presentation.openingWalk == anchor,
              let lands = skill.presentation.landsOn else { return }
        let coordinator = registry.coordinator(for: boardID)
        let text = coordinator?.document[walked]?.island?.document?.text ?? ""
        guard text.contains("Part(\"\(lands)\"") else {
            Trace.line("opening walk landed island=\(walked) section=\(lands) moved=no reason=section not drawn after=\(why)")
            return
        }
        let moved = coordinator?.showRequested(Address(surface: walked, part: lands), reason: "opening walk ended") ?? false
        Trace.line("opening walk landed island=\(walked) section=\(lands) moved=\(moved ? "yes" : "no") after=\(why)")
    }

    static let sceneModeWait: TimeInterval = 2

    /// Waits at most `sceneModeWait` for the reply to decide whether the scene is its own line.
    private func sceneIsOwnLine(walking island: String, token: UInt64, since: Date) async -> Bool {
        let waitStarted = Date()
        while Date().timeIntervalSince(waitStarted) < Self.sceneModeWait {
            if let mode = PresentationSkillRegistry.shared.walkSceneMode(walking: island, since: since.addingTimeInterval(-2)) {
                return mode
            }
            guard walkGeneration == token else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// A parked walk restarts on a later turn about the same subject's skill island; any other turn drops it.
    public func nextTurnStaged(boardID: UUID, section: Decide.SkillSection?, walks: Bool, stops: Bool) {
        guard let parked = parkedWalk, parked.boardID == boardID else { return }
        parkedWalk = nil
        if walks {
            TraceEvents.decision("walk_skipped", ["reason": .string("next_turn_walks")])
            Trace.line("walk dropped island=\(parked.island) reason=the next turn walks")
            return
        }
        if stops {
            TraceEvents.decision("walk_skipped", ["reason": .string("next_turn_stops")])
            Trace.line("walk dropped island=\(parked.island) reason=the next turn stops the walk")
            return
        }
        let subject = Self.boardSubject(boardID)
        guard let section, parked.subject == nil || subject == parked.subject else {
            TraceEvents.decision("walk_skipped", ["reason": .string("next_turn_other_subject")])
            Trace.line("walk dropped island=\(parked.island) reason=the next turn is not about its subject"
                       + " parked_subject=\(parked.subject ?? "none") board_subject=\(subject ?? "none")"
                       + " skill_island_turn=\(section != nil)")
            return
        }
        Trace.line("walk moved island=\(parked.island) to=\(section.island) reason=the turn that queued it was"
                   + " interrupted; the next turn is about subject=\(subject ?? "none")")
        let island = section.island
        let earlier = parked.offer
        walk(boardID: boardID, island: island, anchor: parked.anchor, scene: parked.scene) {
            PresentationSkillRegistry.shared.takeWalkOffer(walking: island) ?? earlier()
        }
    }

    /// After the last Loop, Loops `more` gives that were not played are played next.
    private func playWalks(_ walks: [(statement: String, captions: [String])], from index: Int, firstFrame: Int = 0,
                           boardID: UUID, islandID: String,
                           more: (@MainActor () -> [(statement: String, captions: [String])])? = nil,
                           finally: @escaping @MainActor ([String]) -> Void) {
        guard walks.indices.contains(index) else { return }
        var walk = walks[index]
        // Captions are read at start, so a Frame rewritten during the earlier Loop is heard new.
        if index > 0, let text = registry.coordinator(for: boardID)?.document[islandID]?.island?.document?.text,
           let fresh = Self.walkCaptions(ofLoop: walk.statement, in: text, island: islandID),
           fresh.contains(where: { !$0.isEmpty }),
           fresh != walk.captions {
            Trace.line("walk loop captions refreshed island=\(islandID) loop=\(walk.statement) frames=\(fresh.count)")
            walk.captions = fresh
        }
        let then: @MainActor () -> Void
        if index + 1 < walks.count {
            then = { [weak self] in
                // Loops are read again after each Loop, so one mounted meanwhile joins the walk.
                let played = Set(walks.map(\.statement))
                let added = (more?() ?? []).filter { !played.contains($0.statement) }
                if !added.isEmpty {
                    Trace.line("walk extended island=\(islandID) added=\(added.map(\.statement).joined(separator: ","))"
                               + " reason=loops written while the walk played")
                }
                let next = walks + added
                Trace.line("walk next island=\(islandID) loop=\(next[index + 1].statement)")
                self?.registry.coordinator(for: boardID)?
                    .showRequested(Address(surface: islandID, part: next[index + 1].statement), reason: "walk next loop")
                self?.playWalks(next, from: index + 1, boardID: boardID, islandID: islandID, more: more,
                                finally: finally)
            }
        } else {
            then = { [weak self] in
                // Runs only when the last Loop played to its end; a stop or cut never gets here.
                let played = Set(walks.map(\.statement))
                let added = (more?() ?? []).filter { !played.contains($0.statement) }
                if let self, let next = added.first {
                    Trace.line("walk extended island=\(islandID) added=\(added.map(\.statement).joined(separator: ","))"
                               + " frames=\(added.map { String($0.captions.count) }.joined(separator: "+"))"
                               + " reason=loops written after the walk started")
                    Trace.line("walk next island=\(islandID) loop=\(next.statement)")
                    self.registry.coordinator(for: boardID)?
                        .showRequested(Address(surface: islandID, part: next.statement), reason: "walk next loop")
                    self.playWalks(walks + added, from: index + 1, boardID: boardID, islandID: islandID, more: more,
                                   finally: finally)
                    return
                }
                Trace.line("walk ended island=\(islandID)")
                TurnLedger.mark(TurnLedger.latest, "walk", .done)
                finally(walks.map(\.statement))
            }
        }
        // Frames before `firstFrame` were heard before the pause.
        let from = min(max(0, firstFrame), max(0, walk.captions.count - 1))
        var captions = from == 0 ? walk.captions : walk.captions.enumerated().map { $0.offset < from ? "" : $0.element }
        // Two Loops of one change are joined by one spoken bridge line.
        if index > 0, from == 0, let text = registry.coordinator(for: boardID)?.document[islandID]?.island?.document?.text,
           let bridge = Self.bridgeLine(from: walks[index - 1].statement, to: walk.statement, in: text),
           let first = captions.firstIndex(where: { !$0.isEmpty }) {
            captions[first] = bridge + " " + captions[first]
            Trace.line("walk bridge island=\(islandID) from=\(walks[index - 1].statement) to=\(walk.statement)"
                       + " line=\"\(bridge)\"")
        }
        narrate(boardID: boardID, islandID: islandID, statementID: walk.statement, captions: captions, then: then,
                lastLoop: index + 1 >= walks.count)
    }

    static let resumeOption = "resume_after_answer"
    static let holdOption = "hold_after_answer"

    /// A walk resumes after the answer unless its pack lists `hold_after_answer`.
    static func resumesAfterAnswer(island: String) -> Bool {
        let registry = PresentationSkillRegistry.shared
        guard registry.islandSkill(island) != nil else { return false }
        return !registry.walkOptions(island: island).contains(holdOption)
    }

    static func walkCaptions(ofLoop id: String, in text: String, island: String) -> [String]? {
        PresentationSkillRegistry.shared.walkOptions(island: island).contains("speak_readouts")
            ? LoopIsland.frameCaptionsWithReadouts(ofLoop: id, in: text)
            : LoopIsland.frameCaptions(ofLoop: id, in: text)
    }

    /// Ways deeper and offer line for a pack that offers after its walk (`offer_after_walk`); `nil` otherwise.
    static func waysDeeper(island: String) -> (context: String, line: String)? {
        let skills = PresentationSkillRegistry.shared
        guard skills.walkOptions(island: island).contains("offer_after_walk"),
              let id = skills.islandSkill(island), let skill = skills.skill(id),
              !skill.presentation.offers.isEmpty else { return nil }
        let says = skill.presentation.offers.map(\.says)
        // A pack with layers offers one layer deeper, in contract order.
        let ask = skill.presentation.layers.isEmpty
            ? "Offer the ways deeper below, in one or two sentences in your own words. Name each one concretely."
            : "Offer to go one layer deeper, in one or two sentences in your own words. The ways below are in layer"
                + " order: name the first one that is not on the island yet, concretely. You may name one other way"
                + " that fits the conversation."
        let context = "The walk on the board just ended. " + ask + " Then wait.\n"
            + says.map { "- " + $0 }.joined(separator: "\n")
        return (context, "Ways deeper: " + says.joined(separator: " "))
    }

    /// A paused frame whose caption was heard whole is not said again; the walk goes on from the next.
    static func resumeFrame(_ paused: Int, count: Int, island: String) -> Int {
        let last = max(0, count - 1)
        let from = min(paused, last)
        if WalkCaptionLedger.shared.wasHeard(owner: island, frame: from), from < last {
            Trace.line("walk resume skips heard frame island=\(island) frame=\(from + 1) → \(from + 2)")
            return from + 1
        }
        return from
    }

    /// A walk a question paused does not go on by itself; Bicycle asks to continue.
    private func askToContinue(boardID: UUID, reason: String) {
        guard let paused = pausedWalk, paused.boardID == boardID else { return }
        let token = walkGeneration
        Task { @MainActor [weak self] in
            await self?.voice?.waitForSpeechPause(owner: paused.islandID)
            guard let self else { return }
            guard self.walkGeneration == token, let still = self.pausedWalk, still.boardID == boardID,
                  still.islandID == paused.islandID, still.statementID == paused.statementID else {
                Trace.line("walk continue offer not asked island=\(paused.islandID) reason=a new turn or a cut came first")
                return
            }
            let root = Address(surface: still.islandID, part: still.statementID)
            TurnRecords.holdOffer(Decide.Offer(asked: Decide.Line.continueWalk,
                                               kind: .continueWalk(root: root, step: still.frame + 1)), boardID: boardID)
            Trace.line("walk continue offer asked surface=\(still.islandID) step=\(still.frame + 1) reason=\(reason)")
            await self.voice?.speakIslandLine(Decide.Line.continueWalk)
        }
    }

    static func isAnswerSection(_ anchor: String?) -> Bool {
        anchor?.hasPrefix("what-if-") == true
    }

    private func resumePausedWalk(boardID: UUID, afterAnswer: Bool, reason: String) {
        guard let paused = pausedWalk, paused.boardID == boardID else { return }
        let token = walkGeneration
        Task { @MainActor [weak self] in
            if afterAnswer {
                let waited = await self?.voice?.waitForAnswerHeard(owner: paused.islandID)
                Trace.line("walk resume waited answer_started=\(waited?.started == true ? "yes" : "no")"
                           + " wait_ms=\(waited?.waitedMs ?? 0) island=\(paused.islandID)")
            } else {
                await self?.voice?.waitForSpeechPause(owner: paused.islandID)
            }
            guard let self else { return }
            guard self.walkGeneration == token, let still = self.pausedWalk, still.boardID == boardID,
                  still.islandID == paused.islandID, still.statementID == paused.statementID else {
                Trace.line("walk resume dropped island=\(paused.islandID) reason=cut or replaced before the reply ended")
                return
            }
            self.pausedWalk = nil
            guard let text = self.registry.coordinator(for: boardID)?.document[still.islandID]?.island?.document?.text,
                  let fresh = Self.walkCaptions(ofLoop: still.statementID, in: text, island: still.islandID),
                  !fresh.isEmpty else {
                Trace.line("walk resume dropped island=\(still.islandID) reason=the loop is gone")
                return
            }
            let from = Self.resumeFrame(still.frame, count: fresh.count, island: still.islandID)
            Trace.line("walk resumed id=\(still.islandID) statement=\(still.statementID) frame=\(from + 1) reason=\(reason)"
                       + " paused_frame=\(still.frame + 1)")
            self.narrate(boardID: boardID, islandID: still.islandID, statementID: still.statementID,
                         captions: fresh.enumerated().map { $0.offset < from ? "" : $0.element }, then: still.then,
                         lastLoop: still.lastLoop)
        }
    }

    /// Yes to "continue" resumes a paused walk; no ends it.
    public func answerStaged(boardID: UUID, plan: Decide.TurnPlan,
                              resumeWhiteboard: (@MainActor (Address) async -> Void)?,
                              endWhiteboard: (@MainActor (Address, String) async -> Void)? = nil) {
        // The contrast an earlier frame answer drew goes once the person speaks again.
        if let undo = pendingContrastUndo.removeValue(forKey: boardID), !undo.ops.isEmpty {
            let drawer = makeDrawer(registry, boardID)
            Task { @MainActor in
                let removed = await drawer.draw(undo.ops, allowingClear: false)
                Trace.line("frame answer contrast removed alt=\(undo.alt ?? "none") wrote=\(removed.wrote)")
            }
        }
        // Decide names the held offer the plan answers; the walk's own continue offer is one of them.
        if case let .continueWalk(root, _)? = plan.answeredOffer?.kind, let reply = plan.answersOffer {
            continueAnswered(reply, root: root, boardID: boardID, resumeWhiteboard: resumeWhiteboard,
                             endWhiteboard: endWhiteboard)
        }
        // Answer facts are spent at plan time; the contrast is drawn on the same picture while the voice answers.
        if let frame = plan.answersOnFrame, let key = frame.recordKey {
            ExampleSpentLedger.shared.mark(frame.gives, key: key)
        }
        if let record = plan.authorExampleRecord, plan.authorCompanionOf != nil {
            ExampleSpentLedger.shared.mark(["reason", "property", "naive"], record: record)
        }
        if let frame = plan.answersOnFrame, !frame.contrastDraw.isEmpty {
            let registry = self.registry
            let drawer = makeDrawer(registry, boardID)
            Task { @MainActor in
                let outcome = await drawer.draw(frame.contrastDraw, allowingClear: false)
                Trace.line("frame answer contrast alt=\(frame.contrast ?? "none") drawn=\(outcome.wrote ? "yes" : "no")"
                           + " ids=\(frame.contrastDraw.compactMap(\.id).joined(separator: ","))")
                // The paused picture and its contrast are fitted together and held, so the answer's cues only glow.
                if outcome.wrote, let coordinator = registry.coordinator(for: boardID) {
                    let ids = frame.contrastDraw.compactMap(\.id) + (frame.root?.part.map { [$0] } ?? [])
                    coordinator.walkCamera(hold: true, parts: ids)
                    Trace.line("frame answer contrast camera fit=picture+contrast held=yes parts=\(ids.count)")
                }
            }
        }
        // A whiteboard walk answered on does not go on; its contrast stays until the next turn.
        if let frame = plan.answersOnFrame, !frame.contrastUndo.isEmpty {
            pendingContrastUndo[boardID] = (frame.contrast, frame.contrastUndo)
        }
    }

    private func continueAnswered(_ reply: Decide.OfferReply, root: Address, boardID: UUID,
                                  resumeWhiteboard: (@MainActor (Address) async -> Void)?,
                                  endWhiteboard: (@MainActor (Address, String) async -> Void)?) {
        let loop = pausedWalk.flatMap { paused -> Bool? in
            paused.boardID == boardID && paused.islandID == root.surface
                && (root.part == nil || root.part == paused.statementID) ? true : nil
        } ?? false
        Trace.line("walk continue offer answered \(reply == .accept ? "yes" : "no") surface=\(root.surface)"
                   + " root=\(root.traceName) kind=\(loop ? "loop" : "whiteboard")")
        switch reply {
        case .accept:
            if loop {
                resumePausedWalk(boardID: boardID, afterAnswer: false, reason: "continue offer accepted")
            } else {
                registry.coordinator(for: boardID)?.resetCues(.walkResumed)
            }
        case .decline:
            if loop, let paused = pausedWalk {
                pausedWalk = nil
                if let coordinator = registry.coordinator(for: boardID) {
                    coordinator.walkFrame = nil
                    coordinator.clearFrameMarks(reason: "walk not continued")
                }
                Trace.line("walk state=finished island=\(paused.islandID) statement=\(paused.statementID)"
                           + " step=\(paused.frame + 1)/\(narratingFrameCount) reason=the person said no to continuing")
            } else if let endWhiteboard {
                Task { @MainActor in await endWhiteboard(root, "the person said no to continuing") }
            }
        }
    }

    /// Closing line of an island walk: reason, takeaway, then two offers from the pack's ways deeper. `nil` if nothing to say.
    static func walkOutro(island: String, loops: [String], in text: String, heldOffer: String?)
        -> (line: String, reason: Bool, takeaway: Bool, offers: [String], offerContext: String?)? {
        let registry = PresentationSkillRegistry.shared
        guard let skillID = registry.islandSkill(island), let skill = registry.skill(skillID) else { return nil }
        func firstSentence(_ s: String?) -> String? {
            guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            let end = s.firstIndex { ".!?".contains($0) }.map { s.index(after: $0) } ?? s.endIndex
            return String(s[..<end])
        }
        var reason = loops.first.flatMap { loopSummary($0, in: text) }.flatMap(firstSentence)
        let prose = sectionProse(holding: loops.last ?? "", in: text).flatMap(firstSentence)
        var takeaway = prose ?? (loops.count > 1 ? loops.last.flatMap { loopSummary($0, in: text) }.flatMap(firstSentence) : nil)
        // The last Loop's summary often repeats its last caption, just said; it is not said again.
        let lastSummary = loops.last.flatMap { loopSummary($0, in: text) }.flatMap(firstSentence)
        var dropped = false
        if let summary = lastSummary,
           let heard = loops.last.flatMap({ walkCaptions(ofLoop: $0, in: text, island: island) })?
            .last(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
           repeatsCaption(summary, heard) {
            if loops.count == 1, reason == summary { reason = nil; dropped = true }
            if loops.count > 1, prose == nil, takeaway == summary { takeaway = nil; dropped = true }
            if dropped {
                Trace.line("walk outro summary dropped island=\(island) loop=\(loops.last ?? "none")"
                           + " reason=same as the last caption")
            }
        }
        var offers: [String] = []
        var offerLine: String?
        // An opening walk ends on its gist; the view then moves to the pack's questions.
        let opening = skill.presentation.openingWalk.map { anchor in
            loops.first.map { AppBoardStateProvider.blockLoops(anchor, in: text).contains($0) } ?? false
        } ?? false
        if opening {
            let parts = [reason, takeaway == reason ? nil : takeaway].compactMap { $0 }
            // A summary dropped as a repeat still ends the walk as its pack says.
            if parts.isEmpty, dropped { return ("", false, false, [], nil) }
            guard !parts.isEmpty else { return nil }
            return (parts.joined(separator: " "), reason != nil, takeaway != nil && takeaway != reason, [], nil)
        }
        if let held = heldOffer, !held.isEmpty {
            offerLine = held
            offers = ["held"]
        } else {
            let drawn = Set(AppBoardStateProvider.sectionParts(text).keys)
            let ways = skill.presentation.offers.filter { way in
                way.action != "walk" && (way.section.map { !drawn.contains($0) } ?? true)
            }.prefix(2)
            if !ways.isEmpty {
                offers = ways.map(\.id)
                // The voice model phrases the offer from the ways; the contract's `says` go to it as context.
                let spoken = [reason, takeaway == reason ? nil : takeaway].compactMap { $0 }
                let closing = spoken.isEmpty ? ""
                    : "First say what the walk showed, in one or two short spoken sentences in your own words: \""
                        + spoken.joined(separator: " ") + "\" "
                let context = "The walk on the board just ended. " + closing
                    + "Then make one short, natural offer of what can come next. Name at most two of the ways "
                    + "below, in plain words, as a person would say them. Do not read them as a list, and do not "
                    + "say \"layer\". Then wait.\n" + ways.map { "- " + $0.says }.joined(separator: "\n")
                let noted = (spoken + ["Ways deeper: " + ways.map(\.says).joined(separator: " ")])
                    .joined(separator: " ")
                return (noted, reason != nil, takeaway != nil && takeaway != reason, offers, context)
            }
        }
        let parts = [reason, takeaway == reason ? nil : takeaway, offerLine].compactMap { $0 }
        guard offerLine != nil, !parts.isEmpty else { return nil }
        return (parts.joined(separator: " "), reason != nil, takeaway != nil && takeaway != reason, offers, nil)
    }

    static func repeatsCaption(_ line: String, _ caption: String) -> Bool {
        func normalised(_ s: String) -> String {
            s.lowercased().unicodeScalars
                .map { CharacterSet.alphanumerics.contains($0) ? String($0) : " " }.joined()
                .split(separator: " ").joined(separator: " ")
        }
        let said = normalised(line)
        let heard = normalised(caption)
        return !said.isEmpty && (heard == said || heard.hasSuffix(" " + said))
    }

    static func loopSummary(_ id: String, in text: String) -> String? {
        guard let line = statementLine(id, in: text),
              let match = line.range(of: #",\s*-?\d+\s*,\s*"((?:[^"\\]|\\.)*)"\s*\)\s*$"#, options: .regularExpression)
        else { return nil }
        let tail = line[match]
        guard let open = tail.firstIndex(of: "\"") else { return nil }
        let inner = tail[tail.index(after: open)...].dropLast().trimmingCharacters(in: .whitespaces)
        let summary = inner.hasSuffix("\"") ? String(inner.dropLast()) : inner
        return summary.isEmpty ? nil : summary
    }

    /// The first Prose after the Loop (or its Variants); Prose before it is setup, not the takeaway.
    static func sectionProse(holding id: String, in text: String) -> String? {
        let lines = Dictionary(text.split(separator: "\n").compactMap { raw -> (String, String)? in
            let line = String(raw)
            return OpenUILang.statementID(of: line).map { ($0, line) }
        }, uniquingKeysWith: { first, _ in first })
        for (anchor, ids) in AppBoardStateProvider.sectionParts(text)
        where AppBoardStateProvider.sectionLoops(anchor, in: text).contains(id) {
            guard let at = ids.firstIndex(where: { child in
                child == id || AppBoardStateProvider.blockLoops(child, in: text).contains(id)
            }) else { continue }
            for child in ids[ids.index(after: at)...] {
                guard let line = lines[child], let open = line.range(of: "= Prose(\"") else { continue }
                let rest = line[open.upperBound...]
                if let end = rest.range(of: "\", ") ?? rest.range(of: "\")") { return String(rest[..<end.lowerBound]) }
            }
        }
        return nil
    }

    static func pairedLoops(_ statements: [String], in text: String) -> [String] {
        guard !statements.isEmpty else { return statements }
        var result: [String] = []
        for statement in statements {
            let group = variantsLoops(statement, in: text) ?? adjacentLoops(statement, in: text)
            for loop in group where !result.contains(loop) { result.append(loop) }
        }
        return result
    }

    static func variantsLoops(_ statement: String, in text: String) -> [String]? {
        let variants = text.split(separator: "\n").compactMap { raw -> String? in
            let line = String(raw)
            guard let id = OpenUILang.statementID(of: line), line.contains("= Variants(") else { return nil }
            return id
        }
        return variants.lazy.map { AppBoardStateProvider.blockLoops($0, in: text) }
            .first { $0.count > 1 && $0.contains(statement) }
    }

    /// Exactly two adjacent Loops in one argument list are one walk, as the Loops of a Variants are.
    static func adjacentLoops(_ statement: String, in text: String) -> [String] {
        let lines = AppBoardStateProvider.statementLines(text)
        func isLoop(_ id: String) -> Bool { lines[id].map(AppBoardStateProvider.callee(of:)) == "Loop" }
        guard isLoop(statement) else { return [statement] }
        for (id, line) in lines where id != statement {
            var rest = Substring(line)
            while let open = rest.firstIndex(of: "["), let close = rest[open...].firstIndex(of: "]") {
                let ids = AppBoardStateProvider.bracketIDs(String(rest[open...close]))
                rest = rest[rest.index(after: close)...]
                guard let at = ids.firstIndex(of: statement) else { continue }
                let loops = ids.indices.filter { isLoop(ids[$0]) }
                guard loops.count == 2, loops[1] - loops[0] == 1, loops.contains(at) else { return [statement] }
                return [ids[loops[0]], ids[loops[1]]]
            }
        }
        return [statement]
    }

    /// "That was the old flow. Now the new flow." Loops paired only by adjacency get no bridge line.
    static func bridgeLine(from earlier: String, to later: String, in text: String) -> String? {
        guard variantsLoops(earlier, in: text)?.contains(later) == true,
              let first = loopTitle(earlier, in: text), let second = loopTitle(later, in: text) else { return nil }
        func named(_ title: String) -> String {
            let lowered = title.prefix(1).lowercased() + title.dropFirst()
            return lowered.hasPrefix("the ") ? lowered : "the " + lowered
        }
        return "That was \(named(first)). Now \(named(second))."
    }

    static func loopTitle(_ id: String, in text: String) -> String? {
        guard let line = statementLine(id, in: text), let open = line.range(of: "Loop(\"") else { return nil }
        let rest = line[open.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let title = String(rest[..<end]).trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : title
    }

    static func firstLoop(in text: String) -> String? {
        text.split(separator: "\n").lazy.compactMap { raw -> String? in
            let line = String(raw)
            return LoopIsland.callArguments(line, callee: "Loop") != nil ? OpenUILang.statementID(of: line) : nil
        }.first
    }

    private func notePaused(_ boardID: UUID, _ islandID: String, _ statementID: String, reason: String) {
        guard let loop = narratingLoop, loop.boardID == boardID, loop.islandID == islandID,
              loop.statementID == statementID else { return }
        if narratingLastLoop, frameShown, narratingFrameCount > 0, currentFrame >= narratingFrameCount - 1 {
            pausedWalk = nil
            registry.coordinator(for: boardID)?.walkFrame = nil
            TurnLedger.mark(TurnLedger.latest, "walk", .done)
            Trace.line("walk state=finished island=\(islandID) statement=\(statementID)"
                       + " step=\(currentFrame + 1)/\(narratingFrameCount) reason=last frame shown, its line cut (\(reason))")
            return
        }
        pausedWalk = (boardID, islandID, statementID, currentFrame, narratingThen, narratingLastLoop)
        registry.coordinator(for: boardID)?.walkFrame = .init(
            islandID: islandID, statementID: statementID, frame: currentFrame, ended: false,
            resumes: Self.resumesAfterAnswer(island: islandID))
        framedBoards.insert(boardID)
        Trace.line("walk paused id=\(islandID) statement=\(statementID) frame=\(currentFrame + 1) reason=\(reason)")
        Trace.line("walk state=paused island=\(islandID) statement=\(statementID)"
                   + " step=\(currentFrame + 1)/\(narratingFrameCount) reason=\(reason)")
    }

    public static func statementLine(_ id: String, in document: String) -> String? {
        document.split(separator: "\n").lazy.map(String.init).first { OpenUILang.statementID(of: $0) == id }
    }

    public func narratedDocumentDidChange(boardID: UUID) {
        if let pending = pendingNarration, pending.boardID == boardID {
            let current = registry.coordinator(for: boardID)?.document[pending.islandID]?.island?.document?.text
            // A pending start is kept while its Loop statement is unchanged; it is dropped only
            // when the Loop changed or is gone.
            if current != pending.document {
                let line = pending.document.flatMap { Self.statementLine(pending.statementID, in: $0) }
                let sameLoop = line != nil
                    && current.flatMap { Self.statementLine(pending.statementID, in: $0) } == line
                func captions(_ text: String?) -> [String] {
                    guard sameLoop, let text else { return [] }
                    return Self.walkCaptions(ofLoop: pending.statementID, in: text, island: pending.islandID) ?? []
                }
                let fresh = captions(current)
                let old = captions(pending.document)
                if sameLoop, fresh == old {
                    pendingNarration?.document = current
                    Trace.line("island loop pending kept id=\(pending.islandID) statement=\(pending.statementID)"
                               + " reason=document grew")
                } else if sameLoop, fresh.contains(where: { !$0.isEmpty }) {
                    let from = min(pending.from, fresh.count - 1)
                    Trace.line("island loop pending refreshed id=\(pending.islandID) statement=\(pending.statementID)"
                               + " frame=\(from + 1) reason=frame captions changed")
                    narrate(boardID: boardID, islandID: pending.islandID, statementID: pending.statementID,
                            captions: fresh.enumerated().map { $0.offset < from ? "" : $0.element },
                            then: pending.then, lastLoop: pending.lastLoop)
                    return
                } else {
                    narrationGeneration &+= 1
                    pendingNarration = nil
                    Trace.line("island loop pending dropped id=\(pending.islandID) statement=\(pending.statementID)"
                               + " reason=\(sameLoop ? "no captions left" : "the loop changed or is gone")")
                }
            }
        }
        guard let loop = narratingLoop, loop.boardID == boardID else { return }
        let current = registry.coordinator(for: boardID)?.document[loop.islandID]?.island?.document?.text
        guard current != loop.document else { return }
        // Blocks added while the loop plays leave its frames valid; the walk goes on.
        if let current, let old = loop.document,
           let line = Self.statementLine(loop.statementID, in: old),
           Self.statementLine(loop.statementID, in: current) == line {
            // A Frame can change its caption while the Loop statement stays; the walk goes on with the new captions.
            let fresh = Self.walkCaptions(ofLoop: loop.statementID, in: current, island: loop.islandID) ?? []
            let old = Self.walkCaptions(ofLoop: loop.statementID, in: old, island: loop.islandID) ?? []
            if fresh == old || fresh.isEmpty || !fresh.contains(where: { !$0.isEmpty }) {
                narratingLoop?.document = current
                Trace.line("island loop kept id=\(loop.islandID) statement=\(loop.statementID) reason=document grew")
                return
            }
            let from = min(currentFrame, fresh.count - 1)
            let then = narratingThen
            let lastLoop = narratingLastLoop
            Trace.line("island loop refreshed id=\(loop.islandID) statement=\(loop.statementID) frame=\(from + 1)"
                       + " reason=frame captions changed")
            narrate(boardID: boardID, islandID: loop.islandID, statementID: loop.statementID,
                    captions: fresh.enumerated().map { $0.offset < from ? "" : $0.element }, then: then,
                    lastLoop: lastLoop)
            return
        }
        narrationGeneration &+= 1
        Task {
            await holdNarratedLoop(reason: .replaced, islandID: loop.islandID,
                                   statementID: loop.statementID, generation: loop.generation)
        }
    }
}
