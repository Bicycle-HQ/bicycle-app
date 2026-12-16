import Base
import KnowledgeBase
import Foundation

/// Per board: the snapshot `Decide.plan` reads, the plan staging and the walk player. One each, so plan revisions are recognised and a walk keeps its place.
@MainActor
public final class BoardStagingFactory {
    private let registry: CanvasCoordinatorRegistry
    private let walkRegistry: WalkRegistry
    private let whiteboardProcess: WhiteboardProcessIntent
    private let boardContextProvider: BoardContextProvider
    private let sources: any BoardSnapshotSources
    private let speaker: @MainActor () -> any Speaker
    private let openTasks: @Sendable @MainActor (UUID) -> [Decide.BoardState.OpenTask]

    public var walkRecord: (@Sendable @MainActor (UUID) -> ExampleRecord?)?
    public var capabilities: CapabilityFlags = .mac
    public var boardFolder: (@Sendable @MainActor (UUID) -> String?)?
    public var changeStart: (@Sendable @MainActor (UUID) -> String?)?
    public var codeOpener: (@Sendable @MainActor (UUID, String) async -> Bool)?
    public var serveController: (@MainActor (UUID, Decide.ServeControl, SurfaceID) -> Decide.ServeOutcome)?
    public var loopWalker: (@MainActor (UUID, Decide.SkillSection) -> Bool)?
    public var walkStopper: (@MainActor (UUID, String) -> Void)?
    public var walkLineHeard: (@MainActor (UUID, String) -> Void)?
    /// A turn that does not take the picture paused a walk: board, walk root, turn, paused step (0-based) and whether it landed.
    public var walkPausedByTurn: (@MainActor (UUID, Address, UUID, Int?, Bool) -> Void)?
    public var nextTurnStaged: (@MainActor (UUID, Decide.SkillSection?, Bool, Bool) -> Void)?
    public var skillTurnStaged: (@MainActor (UUID, Decide.TurnPlan) -> Void)?
    public var agentRunStaged: (@MainActor (UUID, Decide.TurnPlan, UUID?) -> Void)?
    public var brainstormStaged: (@MainActor (UUID, Decide.TurnPlan, UUID?) -> Void)?
    public var decisionStaged: (@MainActor (UUID, Decide.TurnPlan, UUID?) -> Void)?
    public var mockupStaged: (@MainActor (UUID, Decide.TurnPlan) -> Void)?
    /// nil when Canvas serves nothing for it.
    public var servedState: (@Sendable @MainActor (UUID, SurfaceID, PreviewDescriptor)
        -> Decide.BoardState.ServedIsland?)?
    public var boardTasks: (@Sendable @MainActor (UUID) -> [BoardTask])?
    public var hasProject: (@Sendable @MainActor (UUID) -> Bool)?
    public var taskRouter: (@Sendable @MainActor (UUID, Decide.BoardTaskRoute, String, [String], UUID) -> Void)?
    public var guideTurn: (@MainActor (UUID, String, Decide.TurnSource) async -> String?)?
    public var guideActive: (@MainActor (UUID) -> Bool)?
    public var guideHoldsSideEffects: (@MainActor (UUID) -> Bool)?
    public var guideQuestion: (@MainActor (UUID) -> Decide.GuideQuestion?)?
    public var guideAnswer: (@MainActor (UUID, Decide.GuideAnswer) -> Bool)?
    public var agentQuestion: (@MainActor (UUID) -> Decide.Offer?)?
    /// Question id, item, answer.
    public var agentAnswer: (@MainActor (String, String, String) -> Bool)?

    public var changeMaps: ChangeMapDesk? {
        didSet {
            changeMaps?.walkPlayer = { [weak self] boardID in
                self?.walkPlayer(for: boardID)
            }
            changeMaps?.say = { [speaker] line in
                let voice = await MainActor.run { speaker() }
                _ = await voice.say(Utterance(line), as: .announcement(.waitForPause))
            }
        }
    }

    public var pullRequestSizes: (any ChangeMapBuilding)?

    private var walkPlayers: [UUID: WalkPlayer] = [:]
    public var holdsWhiteboardWalk: Bool { walkPlayers.values.contains { $0.isHeld } }
    private var planStagings: [UUID: AppPlanStaging] = [:]
    private var placeCaches: [UUID: BoardPlaceCache] = [:]

    public init(registry: CanvasCoordinatorRegistry, walkRegistry: WalkRegistry,
                 whiteboardProcess: WhiteboardProcessIntent, boardContextProvider: BoardContextProvider,
                 sources: any BoardSnapshotSources,
                 speaker: @escaping @MainActor () -> any Speaker,
                 openTasks: @escaping @Sendable @MainActor (UUID) -> [Decide.BoardState.OpenTask]) {
        self.registry = registry
        self.walkRegistry = walkRegistry
        self.whiteboardProcess = whiteboardProcess
        self.boardContextProvider = boardContextProvider
        self.sources = sources
        self.speaker = speaker
        self.openTasks = openTasks
    }

    public func boardStateProvider(for boardID: UUID?) -> any BoardStateProvider {
        guard let boardID else { return EmptyBoardStateProvider() }
        let cache = placeCaches[boardID] ?? BoardPlaceCache()
        placeCaches[boardID] = cache
        return AppBoardStateProvider(
            boardID: boardID, registry: registry, walks: walkRegistry.store(for: boardID),
            sources: sources, openTasks: openTasks, cache: cache, contextProvider: boardContextProvider,
            folder: { [weak self] id in self?.boardFolder?(id) },
            hasProject: { [weak self] id in self?.hasProject?(id) ?? true },
            changeStart: { [weak self] id in self?.changeStart?(id) },
            boardTasks: { [weak self] id in self?.boardTasks?(id) ?? [] },
            servedState: { [weak self] id, island, preview in self?.servedState?(id, island, preview) },
            guideTurn: { [weak self] id, words, source in await self?.guideTurn?(id, words, source) },
            guideActive: { [weak self] id in self?.guideActive?(id) ?? false },
            guideHoldsSideEffects: { [weak self] id in self?.guideHoldsSideEffects?(id) ?? false },
            guideQuestion: { [weak self] id in self?.guideQuestion?(id) },
            agentQuestion: { [weak self] id in self?.agentQuestion?(id) },
            pullRequestSizes: pullRequestSizes,
            walkNarrations: { [weak self] id, root in
                let player = await MainActor.run { self?.existingWalkPlayer(for: id) }
                return await player?.narrations(root: root) ?? []
            },
            walkRecord: { [weak self] id in
                await MainActor.run { self?.walkRecord?(id) }
            },
            capabilities: capabilities)
    }

    public func planStaging(for boardID: UUID?) -> any PlanStaging {
        guard let boardID else { return NoPlanStaging() }
        if let staging = planStagings[boardID] { return staging }
        // The last thing the person said, for the island-block fallback.
        let provider = boardContextProvider
        let staging = AppPlanStaging(boardID: boardID, registry: registry,
                                     walks: walkRegistry.store(for: boardID), player: walkPlayer(for: boardID),
                                     process: whiteboardProcess, turnWords: {
                                         provider.record(for: boardID).conversation.turns
                                             .last(where: { $0.role == .user })?.text
                                     }, say: { [speaker] line in
                                         let voice = await MainActor.run { speaker() }
                                         _ = await voice.say(Utterance(line), as: .announcement(.waitForPause))
                                     }, taskRouter: { [weak self] route, instruction, islands, turn in
                                         await MainActor.run {
                                             self?.taskRouter?(boardID, route, instruction, islands, turn)
                                         }
                                     }, openCode: { [weak self] path in
                                         guard let opener = await self?.codeOpener else { return false }
                                         return await opener(boardID, path)
                                     }, changeMap: { [weak self] action, narrator in
                                         await MainActor.run {
                                             self?.changeMaps?.run(action, boardID: boardID, narrator: narrator) ?? false
                                         }
                                     }, serve: { [weak self] control, island in
                                         await MainActor.run {
                                             self?.serveController?(boardID, control, island) ?? .failed
                                         }
                                     }, guide: { [weak self] answer in
                                         await MainActor.run {
                                             self?.guideAnswer?(boardID, answer) ?? false
                                         }
                                     }, guideHoldsEdits: { [weak self] in
                                         await MainActor.run {
                                             (self?.guideActive?(boardID) ?? false)
                                                 && (self?.guideHoldsSideEffects?(boardID) ?? false)
                                         }
                                     }, agentAnswer: { [weak self] questionID, item, answer in
                                         await MainActor.run {
                                             self?.agentAnswer?(questionID, item, answer) ?? false
                                         }
                                     }, loopWalker: { [weak self] section in
                                         await MainActor.run {
                                             self?.loopWalker?(boardID, section) ?? false
                                         }
                                     }, walkStopper: { [weak self] reason in
                                         await MainActor.run { self?.walkStopper?(boardID, reason) }
                                     }, nextTurnStaged: { [weak self] section, walks, stops in
                                         await MainActor.run { self?.nextTurnStaged?(boardID, section, walks, stops) }
                                     }, skillTurnStaged: { [weak self] plan in
                                         await MainActor.run { self?.skillTurnStaged?(boardID, plan) }
                                     }, agentRunStaged: { [weak self] plan, turn in
                                         await MainActor.run { self?.agentRunStaged?(boardID, plan, turn) }
                                     }, brainstormStaged: { [weak self] plan, turn in
                                         await MainActor.run { self?.brainstormStaged?(boardID, plan, turn) }
                                     }, decisionStaged: { [weak self] plan, turn in
                                         await MainActor.run { self?.decisionStaged?(boardID, plan, turn) }
                                     }, mockupStaged: { [weak self] plan in
                                         await MainActor.run { self?.mockupStaged?(boardID, plan) }
                                     })
        planStagings[boardID] = staging
        return staging
    }

    public func walkPlayer(for boardID: UUID) -> WalkPlayer {
        if let player = walkPlayers[boardID] { return player }
        let player = WalkPlayer(store: walkRegistry.store(for: boardID), speaker: speaker(),
                                fireCue: RegistryCueFiring.make(registry: registry, boardID: boardID),
                                fireCodeLine: RegistryCueFiring.makeCodeLine(registry: registry, boardID: boardID),
                                fireWalkCamera: RegistryCueFiring.makeWalkCamera(registry: registry, boardID: boardID),
                                fireWalkStep: RegistryCueFiring.makeWalkStep(registry: registry, boardID: boardID),
                                lineHeard: { [weak self] line in
                                    Task { @MainActor in self?.walkLineHeard?(boardID, line) }
                                })
        walkPlayers[boardID] = player
        // The hook is read when a notice comes, so a hook set later still hears it.
        Task { [weak self] in
            await player.setOnPausedByTurn { root, turn, pausedAt, landed in
                Task { @MainActor in self?.walkPausedByTurn?(boardID, root, turn, pausedAt, landed) }
            }
        }
        return player
    }

    public func existingWalkPlayer(for boardID: UUID) -> WalkPlayer? {
        walkPlayers[boardID]
    }

    public func walkPlayers(except boardID: UUID?) -> [WalkPlayer] {
        walkPlayers.filter { $0.key != boardID }.map(\.value)
    }

    /// Clear Board. Returns the old walk player for the caller to stop.
    public func forget(boardID: UUID) -> WalkPlayer? {
        planStagings[boardID] = nil
        placeCaches[boardID] = nil
        walkRegistry.remove(boardID)
        return walkPlayers.removeValue(forKey: boardID)
    }
}
