import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard
import VoiceTurn
#if canImport(Observation)
import Observation
#endif

// Decides an authored document should exist, mints its island, streams into it and lands it once. Pushes are throttled because `updateDocument` re-syncs edges on every call.
@MainActor
@Observable
public final class AuthoringCoordinator {

    /// Test seam for the live provider call.
    public typealias Runner = @Sendable (
        AuthoringRunner.Request, VoiceCredential, ModelCall.Authorize?,
        @escaping @Sendable (String) -> Void
    ) async -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>

    /// One author question to the board's agent about the island it writes; `nil` when nobody answered.
    public typealias AskSession = @MainActor (UUID, String, String?) async -> String?

    /// The direct route and credential for a board's agent; a closure so CanvasCore never learns where the ChatGPT bearer is stored.
    public typealias ResolveFallback = @MainActor (UUID) async -> ModelFallbackRoute?
    /// Where an island's repair and its follow-up questions go,
    /// read from the "Island repair" setting for the board a job runs on.
    public enum RepairRoute: Sendable {
        /// No model repair and no follow-up questions.
        case off
        /// The author's own route and model.
        case authorModel
        case route(ModelFallbackRoute)
    }
    public typealias ResolveRepair = @MainActor (UUID) async -> RepairRoute

    /// The provider-specific last mile. Canvas owns judging, the stable island slot and patching it; a renderer
    /// owns turning an evidence-bound `VideoBrief` into a locally playable asset.
    public typealias VideoRenderer = @Sendable (VideoBrief) async -> Result<VideoAsset, VideoRenderFailure>

    public enum State: Sendable, Equatable {
        case running
        case complete(spoken: String)
        case failed(String)
    }

    public struct Job: Identifiable, Sendable, Equatable {
        public let id: UUID
        public let boardID: UUID
        /// A `var`: an amendment whose subject changed lands beside it, on a new island.
        public var islandID: String
        public let title: String
        public var parentIslandID: String?
        public let startedAt: Date
        public var state: State
        public let topic: String?
        /// An amendment's patches, one per block; empty for every other job.
        public var patches: [Patch] = []
        /// Parts the person asked for that are still missing after the repair; `nil` when none.
        public var missingParts: String?

        public init(
            id: UUID, boardID: UUID, islandID: String, title: String,
            parentIslandID: String?, startedAt: Date, state: State, topic: String? = nil
        ) {
            self.topic = topic
            self.id = id
            self.boardID = boardID
            self.islandID = islandID
            self.title = title
            self.parentIslandID = parentIslandID
            self.startedAt = startedAt
            self.state = state
        }
    }

    /// Board facts an amendment needs at landing; never sent to the model.
    public struct AmendContext: Sendable, Equatable {
        public let runID: UUID
        /// Folded away once the amendment lands; `nil` when there is no working island.
        public let workingIslandID: String?

        public init(runID: UUID, workingIslandID: String?) {
            self.runID = runID
            self.workingIslandID = workingIslandID
        }
    }

    /// How often a mid-stream push is allowed to land, per job. Both islands
    /// stream through the same writer, so this is its interval.
    public static var pushInterval: TimeInterval { StreamingIslandWriter<AuthoredTextSource>.pushInterval }

    private struct Stream {
        let boardID: UUID
        let islandID: String
        /// Read at `author` time: Settings can rewrite the route mid-call.
        let model: String
        /// The working island's folded timeline when writing into it; `nil` for a minted island.
        let fold: (statements: [String], rootID: String)?
        /// Kept here because `finish` checks the answer against it after the request is gone.
        var amend: Amend?
        /// The report the spoken line is checked against; empty for a `.followUp`.
        let units: [LookupUnit]
        var video: VideoBrief?
        /// A non-showing writer (amendment, repair) never shows a half-written fragment over a finished document.
        var writer: StreamingIslandWriter<AuthoredTextSource>
        @MainActor var buffer: String { writer.source.buffer }
        var onFirstContent: (@MainActor (Job) -> Void)?
        /// Shows a minted answer island the first time it has content.
        var showsOnFirstContent = false
        var minted = false
        /// A voice turn's new island takes the camera on its first show.
        var takesCamera = false
        /// A background section rewrite moves neither camera nor scroll: a walk may be playing.
        var staysOutOfView = false
        /// An unasked update of a skill island moves neither camera nor scroll.
        var skillIslandUpdate = false
        /// Trace only.
        var startedAt: Date?
        var firstChunkAt: Date?
        var chunks = 0
        var sourceKind = ""
        var followUpParent: String?

        struct Amend {
            let previousText: String
            /// Detects a second amendment overwriting this one: the revision moves only on a journaled write.
            let previousRevision: Int
            let question: String
            let anchorBlockID: String?
            /// A spoken question's answer lands as its own section at the end.
            var appendsSection = false
            let complete: Bool
            let context: AmendContext?
            var promptChars = 0
        }
    }

    private let registry: any BoardSurfaces
    private let credential: () -> VoiceCredential?
    private let systemPrompt: String
    private let model: () -> String
    private let enabled: () -> Bool
    /// Auth not known when the request was built (the ChatGPT bearer); `nil` when `credential()` is complete.
    private let authorize: () -> ModelCall.Authorize?
    /// Earlier readers' questions about a subject; a closure because the ledger is a `Journal` CanvasCore cannot name.
    private let anticipate: (UUID, String) -> [PriorQuestion]
    private let runner: Runner
    private let askSession: AskSession
    private let resolveFallback: ResolveFallback
    private let resolveRepair: ResolveRepair
    private let followUpRunner: Runner?
    private let videoRenderer: VideoRenderer?
    private let clock: () -> Date
    private let scheduler: (TimeInterval, @escaping @MainActor () -> Void) -> Void

    public private(set) var jobs: [Job] = []
    /// Voice-turn jobs: a landed one becomes the next turn's default subject.
    @ObservationIgnored private var voiceTurnJobs: Set<UUID> = []
    /// Jobs minting a presentation skill island, which opens expanded on first content.
    @ObservationIgnored private var expandsOnFirstContent: Set<UUID> = []

    @ObservationIgnored private var outcomeObservers: [WeakIslandOutcomeObserver] = []

    /// When installed, every landed island writes a working-memory entry. Nil writes nothing.
    public var workingMemory: (any WorkingMemoryCacheWriting)?
    public var boardRetrieval: BoardRetrievalIndex?

    private func noteLanded(_ job: Job, stream: Stream, outcome: AuthoringRunner.Outcome) {
        let title = Self.cardHeaderTitle(in: outcome.text) ?? job.title
        boardRetrieval?.upsert(BoardIslandText.source(
            boardID: job.boardID, islandID: job.islandID, title: title, units: stream.units))
        guard let workingMemory else { return }
        workingMemory.upsert(
            boardID: job.boardID, id: PainterMemoryEntry.id(islandID: job.islandID),
            text: PainterMemoryEntry.text(
                title: Self.cardHeaderTitle(in: outcome.text) ?? job.title,
                claim: DispatchMemoryEntry.firstClaim(in: stream.units),
                units: stream.units),
            source: PainterMemoryEntry.source)
    }
    public var trace: (@Sendable (String) -> Void)?

    @ObservationIgnored private var streams: [UUID: Stream] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Kept so a render-error retry rebuilds the request with `errors:` set.
    @ObservationIgnored private var openRequests: [UUID: AuthoringRunner.Request] = [:]
    /// A landed non-amend job, kept so it can be re-authored after a render error.
    @ObservationIgnored private var landedPasses:
        [UUID: (request: AuthoringRunner.Request, stream: Stream, text: String)] = [:]
    /// Keyed by job so a video finishing before or after the author lands the same way.
    @ObservationIgnored private var videoStates: [UUID: IslandVideoBlock.State] = [:]
    @ObservationIgnored private var videoTasks: [UUID: Task<Void, Never>] = [:]
    /// Job ids that have already spent their one render-error retry.
    @ObservationIgnored private var renderRetried: Set<UUID> = []
    @ObservationIgnored private var followUpTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var followUpQuestions: [UUID: [String]] = [:]
    @ObservationIgnored public var knowledgeSummary: (@MainActor (UUID) -> String?)?

    public init(
        registry: any BoardSurfaces,
        credential: @escaping () -> VoiceCredential?,
        systemPrompt: String,
        model: @escaping () -> String,
        enabled: @escaping () -> Bool,
        // Read per job: Settings rewrites the file on every keystroke.
        authorize: @escaping () -> ModelCall.Authorize? = { nil },
        anticipate: @escaping (UUID, String) -> [PriorQuestion] = { _, _ in [] },
        askSession: @escaping AskSession = { _, _, _ in nil },
        resolveFallback: @escaping ResolveFallback = { _ in nil },
        resolveRepair: @escaping ResolveRepair = { _ in .authorModel },
        videoRenderer: VideoRenderer? = nil,
        runner: @escaping Runner,
        followUpRunner: Runner? = nil,
        clock: @escaping () -> Date = Date.init,
        scheduler: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = { interval, action in
            Task { @MainActor in
                try? await sleepWithoutStalling(seconds: interval)
                action()
            }
        }
    ) {
        self.registry = registry
        self.credential = credential
        self.systemPrompt = systemPrompt
        self.model = model
        self.enabled = enabled
        self.authorize = authorize
        self.anticipate = anticipate
        self.askSession = askSession
        self.resolveFallback = resolveFallback
        self.resolveRepair = resolveRepair
        self.followUpRunner = followUpRunner
        self.videoRenderer = videoRenderer
        self.runner = runner
        self.clock = clock
        self.scheduler = scheduler
    }

    /// Deterministic, so a caller holding only the job can name its island.
    public static func islandID(for jobID: UUID) -> String {
        "answer-\(jobID.uuidString.lowercased())"
    }

    public var videoRenderingAvailable: Bool { videoRenderer != nil }

    // MARK: - Starting a job

    /// Mints the island (or writes `into` the working island), links it, and starts the call; `nil` when authoring is off, there is no credential, or the board is closed (each traced).
    /// The island is minted before the call so a filling card is the feedback. A question gets one island, so `into` writes into the working island when it is still on the board.
    @discardableResult
    public func author(
        boardID: UUID,
        source: AuthoringRunner.Request.Source,
        title: String,
        parentIslandID: String?,
        anchor: IslandDocument.Anchor?,
        into existingIslandID: String? = nil,
        mintAs reservedIslandID: String? = nil,
        fold: (statements: [String], rootID: String)? = nil,
        amendContext: AmendContext? = nil,
        reader: String? = nil,
        form: DispatchForm? = nil,
        said: String? = nil,
        questionAtEnd: String? = nil,
        video: VideoBrief? = nil,
        topic: String? = nil,
        records: String = "[]",
        images: [LookupImage] = [],
        instructions: AuthorInstructions? = nil,
        prepared: AuthoringRunner.Outcome? = nil,
        preparedKey: String? = nil,
        onFirstContent: (@MainActor (Job) -> Void)? = nil,
        onFinished: (@MainActor (Job, Bool) -> Void)? = nil
    ) -> Job? {
        guard enabled() else {
            emit("authoring skipped — switched off in Settings")
            return nil
        }
        guard let credential = credential() else {
            emit("authoring skipped — no credential")
            return nil
        }
        guard let coordinator = registry.surface(for: boardID) else {
            emit("authoring skipped — board \(boardID.uuidString.prefix(8)) is not open")
            return nil
        }

        let jobID = UUID()
        let chosenModel = model()

        let islandID: String
        let parent: String?
        var minted = false
        /// Lets the landing detect that the document changed under it.
        let startedAtRevision: Int
        if let existingIslandID, let existing = coordinator.document[existingIslandID]?.island?.document {
            islandID = existingIslandID
            parent = existing.parentIslandID
            startedAtRevision = existing.revision
        } else {
            if let existingIslandID {
                emit("authoring into missing island id=\(existingIslandID) — minting one instead")
            }
            let reserved = reservedIslandID.flatMap { coordinator.document[$0] == nil ? $0 : nil }
            if let reservedIslandID, reserved == nil {
                emit("authoring reserved id=\(reservedIslandID) already on the board — minting under the job's id")
            }
            islandID = reserved ?? Self.islandID(for: jobID)
            parent = parentIslandID
            minted = true
            startedAtRevision = 0
            let document = IslandDocument(
                source: .authored(jobID: jobID, model: chosenModel),
                parentIslandID: parentIslandID,
                anchor: anchor
            )
            coordinator.mintIsland(
                id: islandID, type: "openui", title: title,
                document: document, parentIslandID: parentIslandID, size: nil,
                cause: source.traceKind
            )
            if let parentIslandID {
                coordinator.addConversationEdge(from: parentIslandID, to: islandID, label: title)
            }
        }

        let job = Job(
            id: jobID, boardID: boardID, islandID: islandID, title: title,
            parentIslandID: parent, startedAt: clock(), state: .running, topic: topic
        )
        jobs.append(job)
        var amend: Stream.Amend?
        if case let .amend(existingDocument, question, anchorBlockID, material) = source {
            let complete: Bool
            if case let .work(debrief: debrief, units: _, detail: _, facts: _, terms: _,
                              mode: _, promise: _, usualAnswer: _, followUps: _) = material {
                complete = debrief.complete == true
            } else {
                complete = false
            }
            amend = Stream.Amend(
                previousText: existingDocument, previousRevision: startedAtRevision,
                question: question, anchorBlockID: anchorBlockID,
                appendsSection: source.isVoiceTurn,
                complete: complete, context: amendContext
            )
        }
        let units: [LookupUnit] = switch source {
        case let .lookup(brief: _, detail: _, facts: _, terms: _, units: units,
                         mode: _, promise: _, usualAnswer: _, followUps: _): units
        case let .work(brief: _, debrief: _, units: units, detail: _, facts: _, terms: _,
                       mode: _, promise: _, usualAnswer: _, followUps: _): units
        case let .amend(existingDocument: _, question: _, anchorBlockID: _,
                        material: .lookup(detail: _, facts: _, terms: _, units: units,
                                          mode: _, promise: _, usualAnswer: _, followUps: _)): units
        case let .amend(existingDocument: _, question: _, anchorBlockID: _,
                        material: .work(debrief: _, units: units, detail: _, facts: _, terms: _,
                                        mode: _, promise: _, usualAnswer: _, followUps: _)): units
        case .followUp, .amend, .voiceTurn: []
        }
        // Bind the brief to the job id once, so its directory and URL survive later patches.
        let jobVideo = video?.assigned(to: jobID)
        // A companion island docks beside the whiteboard at its own size; it never fills the board or takes the camera.
        let companion = instructions?.isCompanion == true
        if companion {
            companionIslands.insert(islandID)
            if let record = instructions?.exampleRecord {
                PresentationSkillRegistry.shared.rememberCompanionExample(record, island: islandID, board: boardID)
            }
        }
        if minted, !companion, let recipe = instructions?.recipe, !recipe.isGeneral { expandsOnFirstContent.insert(jobID) }
        let showsOnFirstContent = minted && source.isPersonsQuestion && !companion
        let writer = makeWriter(jobID: jobID, boardID: boardID, islandID: islandID, fold: fold,
                                showing: amend == nil,
                                watchesFirstContent: onFirstContent != nil || showsOnFirstContent
                                    || expandsOnFirstContent.contains(jobID))
        streams[jobID] = Stream(
            boardID: boardID, islandID: islandID, model: chosenModel, fold: fold, amend: amend,
            units: units, video: jobVideo, writer: writer, onFirstContent: onFirstContent
        )
        streams[jobID]?.showsOnFirstContent = showsOnFirstContent
        streams[jobID]?.minted = minted
        if minted, !companion, case .voiceTurn = source { streams[jobID]?.takesCamera = true }
        if companion {
            streams[jobID]?.staysOutOfView = true
            emit("companion island start id=\(islandID) beside=\(instructions?.companionOf ?? "none") camera=kept"
                 + " record=\(instructions?.exampleRecord == nil ? "no" : "yes")")
        }
        // A voice turn's amendment takes the camera, except background section rewrites, which would cut off a playing walk.
        if instructions?.rewritesOnlySections == true { streams[jobID]?.staysOutOfView = true }
        if case .amend = source, source.isVoiceTurn, instructions?.addsSections != true,
           instructions?.rewritesOnlySections != true, !companion {
            streams[jobID]?.takesCamera = true
        }
        // An unasked amendment of a skill island stays out of view.
        if case .amend = source, streams[jobID]?.takesCamera != true {
            let recipe = instructions?.recipe.map { !$0.isGeneral } ?? false
            let held = PresentationSkillRegistry.shared.islandSkill(islandID)
                .map { PresentationSkill.normalisedID($0) != PresentationSkill.generalID } ?? false
            if recipe || held { streams[jobID]?.skillIslandUpdate = true }
        }
        if source.isVoiceTurn { voiceTurnJobs.insert(jobID) }
        // The voice's words go first on the island, except on a skill island, whose recipe owns the first section.
        if instructions?.recipe != nil, Self.voiceTurnOutline(source) != nil {
            emit("[canvas island-plan] spoken block skipped id=\(islandID) reason=presentation skill recipe")
        } else if let outline = Self.voiceTurnOutline(source) {
            startVoiceWords(outline, boardID: boardID, islandID: islandID)
        }
        streams[jobID]?.startedAt = clock()
        streams[jobID]?.sourceKind = source.traceKind
        if case let .followUp(question: _, parentDocument: parentDocument, anchorText: _) = source {
            streams[jobID]?.followUpParent = parentDocument
        }
        if let video = jobVideo, let videoRenderer {
            startVideo(video, jobID: jobID, renderer: videoRenderer)
        }
        let sizes = source.traceSizes
        emit(
            "authoring island start id=\(islandID) board=\(boardID.uuidString.prefix(8))"
                + " parent=\(parent ?? "none") model=\(chosenModel)"
                + " source=\(source.traceKind) question_chars=\(sizes.questionChars)"
                + " parent_bytes=\(sizes.parentBytes) new_material_bytes=\(sizes.newMaterialBytes)"
        )
        let facts = ContentFacts.of(source, records: records)
        emit(facts.traceLine + " id=\(islandID) source=\(source.traceKind)")
        var block = instructions?.block(facts: facts)
        // On a replay board the author draws structure and adds only what is new.
        if ChatReplayBoards.shared.isReplaying(boardID) {
            let replay = Self.replayStepLines(shownBefore: ChatReplayBoards.shared.shownBefore(for: boardID),
                                              recordedAnswer: ChatReplayBoards.shared.recordedAnswer(for: boardID))
            block = [block, replay].compactMap { $0 }.joined(separator: "\n")
        }
        if let block {
            emit(AuthorInstructions.traceLine(block, islandID: islandID, source: source.traceKind))
        }
        let mandatory = instructions.map {
            MandatoryParts(format: $0.namedFormat, links: MandatoryParts.itemLinks(source, records: records),
                           anchors: { if case .amend = source { return [] } else { return $0.mandatoryAnchors } }($0),
                           figure: $0.mandatoryFigure)
        }.flatMap { $0.isEmpty ? nil : $0 }

        let earlier = anticipated(for: source, boardID: boardID)
        let request = AuthoringRunner.Request(
            jobID: jobID.uuidString, source: source, systemPrompt: systemPrompt, model: chosenModel,
            priorQuestions: earlier?.questions ?? [], reader: reader, form: form, said: said,
            questionAtEnd: questionAtEnd, records: records, images: images, instructions: block
        )
        if let earlier {
            emit("authoring anticipated subject=\(earlier.subject)"
                 + " questions=\(request.priorQuestions.count)")
        }
        recorded(request)
        if case let .amend(existingDocument, question, anchorBlockID, _) = source {
            let chars = request.systemPrompt.count + AuthoringRunner.userPrompt(for: request).count
            streams[jobID]?.amend?.promptChars = chars
            let full = IslandAmendOps.targetedSections(in: existingDocument, question: question,
                                                       anchorBlockID: anchorBlockID)
            emit("island amend prompt island=\(islandID) sections=\(IslandAmendOps.rootChildren(existingDocument).count)"
                 + " full=\(Self.names(full)) island_chars=\(existingDocument.count) prompt_chars=\(chars)")
        }
        let runner = self.runner
        let authorize = self.authorize()
        // Captures `self` strongly: a vanished coordinator would leave a half-written island.
        let onChunk: @Sendable (String) -> Void = { chunk in
            Task { @MainActor in self.ingest(jobID: jobID, chunk: chunk) }
        }
        tasks[jobID] = Task { @MainActor in
            // A document already being written ahead under `preparedKey` is awaited, never written twice.
            var prepared = prepared
            let recordedAnswer = prepared == nil
                ? LearnAnswerCompile.document(source: source, title: title, instructions: instructions) : nil
            if prepared == nil, let recordedAnswer {
                prepared = AuthoringRunner.Outcome(text: recordedAnswer, spoken: "", stopReason: nil)
            }
            // A what-if of the exchange record compiles into its section with no author call.
            if prepared == nil, let whatIf = instructions?.whatIf, let record = instructions?.exampleRecord,
               let previous = coordinator.document[islandID]?.island?.document?.text {
                if let added = ExchangeCompile.whatIf(whatIf, record: record, previous: previous),
                   Self.structuralErrors(in: added.text).isEmpty {
                    prepared = AuthoringRunner.Outcome(text: added.text, spoken: "", stopReason: nil)
                    self.emit("what-if amended island=\(islandID) section=what-if-\(whatIf) source=record"
                              + " frames=\(added.compiled.frames) lost=\(added.compiled.lost)")
                } else {
                    self.emit("what-if not compiled island=\(islandID) id=\(whatIf); the author writes it")
                }
            }
            if prepared == nil, let preparedKey {
                if let running = self.preparing[preparedKey] {
                    self.emit("authoring attached to the document written ahead id=\(islandID) key=\(preparedKey)")
                    await running.value
                }
                prepared = self.takePrepared(preparedKey)
                if prepared == nil {
                    self.emit("authoring written ahead gave nothing id=\(islandID) key=\(preparedKey); writing now")
                }
            }
            let finished: @MainActor (Bool) -> Void = { ok in
                TurnLedger.markScoped(ok ? .done : .failed, reason: ok ? nil : "job_failed",
                                      fields: ["island": islandID])
                guard let onFinished, let job = self.jobs.first(where: { $0.id == jobID }) else { return }
                onFinished(job, ok)
            }
            if Task.isCancelled {
                finished(false)
                return
            }
            if let recordedAnswer {
                self.emit("companion answer source=spoken_reply states=record model_call=skipped island=\(islandID)")
                onChunk(recordedAnswer)
                self.finish(jobID: jobID, result: .success(.init(text: recordedAnswer, spoken: "", stopReason: nil)))
                finished(true)
                return
            }
            let streamed: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>
            if let prepared {
                self.emit("authoring prepared document used id=\(islandID) chars=\(prepared.text.count)")
                onChunk(prepared.text)
                streamed = .success(prepared)
            } else {
                streamed = await runner(request, credential, authorize, onChunk)
            }
            let first = self.duplicateRefsRemoved(
                await self.fallingThrough(streamed, request: request, boardID: boardID, onChunk: onChunk),
                jobID: request.jobID)
            // The first pass lands at once and a NEEDS answer amends it later; an amendment keeps the old order.
            let isAmend = if case .amend = request.source { true } else { false }
            if case let .success(outcome) = first, let needs = outcome.needs, !isAmend {
                await self.landingThenAnsweringNeeds(
                    first, needs: needs, request: request, boardID: boardID, credential: credential,
                    authorize: authorize, onChunk: onChunk)
                finished(true)
                return
            }
            let answered = await self.answeringNeeds(
                first, request: request, boardID: boardID, credential: credential,
                authorize: authorize, onChunk: onChunk
            )
            // At most two reruns; a third call is a job that never lands.
            let corrected = await self.fixingErrors(
                answered.result, request: request, boardID: boardID, credential: credential,
                authorize: authorize, onChunk: onChunk, budget: 2 - answered.reruns
            )
            // A malformed finished document is never marked complete, even past the rerun budget.
            var result: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>
            if case .amend = request.source {
                result = corrected
            } else if case let .success(outcome) = corrected {
                let errors = Self.structuralErrors(in: outcome.text)
                result = errors.isEmpty ? corrected
                    : self.landingWhatRenders(outcome, errors: errors, jobID: request.jobID)
            } else {
                result = corrected
            }
            // A compiled walk splice that would not render keeps the author's document.
            if let compiled = instructions?.exchangeExample, !isAmend, case let .success(outcome) = result {
                let anchor = instructions?.recipe?.walkAnchor ?? "example"
                if let spliced = ExchangeCompile.spliced(outcome.text, compiled: compiled, anchor: anchor) {
                    result = .success(AuthoringRunner.Outcome(text: spliced, spoken: outcome.spoken,
                                                              needs: outcome.needs, stopReason: outcome.stopReason))
                    self.emit("exchange spliced id=\(islandID) section=\(anchor) part=\(compiled.partID)")
                    ExchangeRecordStore.shared.set(compiled.record, island: islandID)
                } else {
                    self.emit("exchange splice failed id=\(islandID) section=\(anchor); author's document kept")
                }
            }
            if let mandatory, case let .success(outcome) = result {
                result = await self.checkingMandatory(
                    outcome, mandatory: mandatory, request: request, boardID: boardID, islandID: islandID,
                    credential: credential, authorize: authorize, onChunk: onChunk)
            }
            // A companion island drops blocks that redraw the example; no model repair runs.
            if companion || self.companionIslands.contains(islandID), case let .success(outcome) = result {
                result = await self.filteringCompanion(
                    outcome, instructions: instructions, request: request, boardID: boardID, islandID: islandID,
                    credential: credential, authorize: authorize, onChunk: onChunk)
            }
            self.finish(jobID: jobID, result: result)
            if case .success = result { finished(true) } else { finished(false) }
        }
        return job
    }

    // MARK: - Documents written ahead

    /// Documents written ahead with no island, so the first visual lands at once. Only documents without structural errors are kept.
    @ObservationIgnored private var preparedDocuments: [String: AuthoringRunner.Outcome] = [:]
    @ObservationIgnored private var failedHeaderTitles: [UUID: String] = [:]
    @ObservationIgnored private var preparing: [String: Task<Void, Never>] = [:]

    /// Returns false when one is kept or in flight for `key`, or there is no route.
    @discardableResult
    public func prepare(
        key: String, boardID: UUID, source: AuthoringRunner.Request.Source,
        instructions: AuthorInstructions?, done: (@MainActor (_ ms: Int, _ kept: Bool) -> Void)? = nil
    ) -> Bool {
        guard preparedDocuments[key] == nil, preparing[key] == nil else { return false }
        guard enabled(), let credential = credential() else {
            emit("authoring prepare skipped key=\(key) reason=no route")
            return false
        }
        let jobID = UUID()
        let facts = ContentFacts.of(source, records: "[]")
        let request = AuthoringRunner.Request(
            jobID: jobID.uuidString, source: source, systemPrompt: systemPrompt, model: model(),
            priorQuestions: [], reader: nil, form: nil, said: nil,
            questionAtEnd: nil, records: "[]", images: [], instructions: instructions?.block(facts: facts))
        let runner = self.runner
        let authorize = self.authorize()
        let started = clock()
        emit("authoring prepare start key=\(key) board=\(boardID.uuidString.prefix(8)) model=\(request.model)")
        preparing[key] = Task { @MainActor in
            let streamed = await runner(request, credential, authorize, { _ in })
            let result = self.duplicateRefsRemoved(
                await self.fallingThrough(streamed, request: request, boardID: boardID, onChunk: { _ in }),
                jobID: request.jobID)
            let ms = Int(self.clock().timeIntervalSince(started) * 1000)
            self.preparing[key] = nil
            var kept = false
            switch result {
            case let .success(outcome):
                let errors = Self.structuralErrors(in: outcome.text)
                if errors.isEmpty, !outcome.text.isEmpty {
                    self.preparedDocuments[key] = outcome
                    kept = true
                    self.emit("authoring prepare done key=\(key) ms=\(ms) chars=\(outcome.text.count)")
                } else {
                    self.emit("authoring prepare dropped key=\(key) ms=\(ms) errors=\(errors.prefix(3).joined(separator: "; "))")
                }
            case let .failure(failure):
                self.emit("authoring prepare failed key=\(key) ms=\(ms) error=\(failure)")
            }
            done?(ms, kept)
        }
        return true
    }

    public func isPreparing(_ key: String) -> Bool { preparing[key] != nil }

    public func peekPrepared(_ key: String) -> AuthoringRunner.Outcome? { preparedDocuments[key] }

    public func takePrepared(_ key: String) -> AuthoringRunner.Outcome? {
        preparedDocuments.removeValue(forKey: key)
    }

    /// Companion island ids; a later amendment of one is filtered the same way.
    @ObservationIgnored private var companionIslands: Set<String> = []

    /// A companion must not redraw the example; generated examples are never model-repaired.
    private func filteringCompanion(
        _ outcome: AuthoringRunner.Outcome, instructions: AuthorInstructions?, request: AuthoringRunner.Request,
        boardID: UUID, islandID: String, credential: VoiceCredential,
        authorize: ModelCall.Authorize?, onChunk: @escaping @Sendable (String) -> Void
    ) async -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure> {
        let keep = instructions?.sections.map { Set($0 + ["questions"]) }
        let (text, dropped) = AuthorInstructions.companionFiltered(
            outcome.text, walkAnchor: instructions?.recipe?.walkAnchor, keepOnly: keep)
        emit("companion island source=writer semantic_check=off dropped=\(dropped.joined(separator: ",")) id=\(islandID)")
        return .success(.init(text: text, spoken: outcome.spoken, needs: outcome.needs, stopReason: outcome.stopReason))
    }

    static func partAnchors(in text: String) -> [String] {
        text.split(separator: "\n").compactMap { raw -> String? in
            guard let range = raw.range(of: "Part(\"") else { return nil }
            let rest = raw[range.upperBound...]
            guard let close = rest.firstIndex(of: "\"") else { return nil }
            return String(rest[..<close])
        }
    }

    static func literalText(of document: String) -> String {
        var out: [String] = []
        var current = ""
        var quoted = false
        var escaped = false
        for character in document {
            if quoted {
                if escaped {
                    escaped = false
                    current.append(character == "n" ? "\n" : character)
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    quoted = false
                    out.append(current)
                    current = ""
                } else {
                    current.append(character)
                }
            } else if character == "\"" {
                quoted = true
            }
        }
        return out.joined(separator: "\n")
    }

    /// Checks mandatory parts and asks for one repair naming the missing ones; a repair that leaves less missing replaces the first pass.
    private func checkingMandatory(
        _ outcome: AuthoringRunner.Outcome, mandatory: MandatoryParts, request: AuthoringRunner.Request,
        boardID: UUID, islandID: String, credential: VoiceCredential,
        authorize: ModelCall.Authorize?, onChunk: @escaping @Sendable (String) -> Void
    ) async -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure> {
        // An amendment's reply holds only its sections, so the island is checked with it.
        var island = ""
        if case let .amend(existingDocument, _, _, _) = request.source { island = existingDocument + "\n" }
        let missing = mandatory.missing(in: island + outcome.text)
        emit(MandatoryParts.traceLine(missing, islandID: islandID, round: 1))
        guard !missing.isEmpty else { return .success(outcome) }
        var landing = outcome
        var left = missing
        let errors = "Missing mandatory parts (the material's `Mandatory` line):\n"
            + missing.map { "- \($0.repair)" }.joined(separator: "\n")
            + "\nPrevious generation:\n\(outcome.text.prefix(8_000))"
        // `nil` when no repair ran or it ran past `repairLimit`.
        let again: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>?
        switch await repairRoute(boardID, job: request.jobID, reason: "contradiction_or_mandatory") {
        case .off:
            emit("authoring repair off job=\(request.jobID)")
            again = nil
        case let .route(repair):
            silence(request.jobID)
            emit("authoring repair route=\(repair.route) model=\(repair.model) job=\(request.jobID) reason=mandatory")
            ChatReplayBoards.shared.authoringRepairStarted(board: boardID)
            let second = AuthoringRunner.Request(
                jobID: request.jobID, source: request.source, systemPrompt: request.systemPrompt,
                model: repair.model, priorQuestions: request.priorQuestions,
                needsAnswer: request.needsAnswer, needsBase: request.needsBase, reader: request.reader,
                form: request.form, said: request.said,
                errors: errors, questionAtEnd: request.questionAtEnd, records: request.records, images: request.images,
                instructions: request.instructions
            )
            again = await limitingRepair(request) {
                await ModelTrace.$route.withValue(repair.route) {
                    await self.runner(self.recorded(second), repair.credential, repair.authorize, onChunk)
                }
            }
        case .authorModel:
            silence(request.jobID)
            again = await limitingRepair(request) {
                await self.runAgain(request, errors: errors, credential: credential, authorize: authorize,
                                    onChunk: onChunk)
            }
        }
        if case let .success(fixed)? = again.map({ duplicateRefsRemoved($0, jobID: request.jobID) }) {
            let isAmend = if case .amend = request.source { true } else { false }
            let text = isAmend ? fixed.text : Self.fixingInCode(fixed.text)
            let repaired = AuthoringRunner.Outcome(text: text, spoken: fixed.spoken, needs: fixed.needs,
                                                   stopReason: fixed.stopReason)
            let stillMissing = mandatory.missing(in: island + text)
            // A repair replaces the first pass only when it is better; not applied to amendments.
            let rejected = isAmend ? nil : Self.repairRejection(repaired, replacing: outcome.text)
            if let rejected {
                emit("authoring repair rejected id=\(islandID) reason=\(rejected)")
            } else if (isAmend || Self.structuralErrors(in: text).isEmpty), stillMissing.count <= missing.count {
                landing = repaired
                left = stillMissing
            }
            emit(MandatoryParts.traceLine(stillMissing, islandID: islandID, round: 2))
        } else if again != nil {
            emit("authoring mandatory repair failed job=\(request.jobID) — landing the first")
        }
        if let asked = MandatoryParts.spoken(left), let id = UUID(uuidString: request.jobID),
           let index = jobs.firstIndex(where: { $0.id == id }) {
            jobs[index].missingParts = asked
        }
        return .success(landing)
    }

    /// Re-runs only the author call after a content-filter refusal: first the direct API route for the board's agent, else the agent CLI non-streaming. No third attempt.
    private func fallingThrough(
        _ result: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>,
        request: AuthoringRunner.Request, boardID: UUID,
        onChunk: @escaping @Sendable (String) -> Void
    ) async -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure> {
        guard case .failure(.refused) = result else { return result }

        if let fallback = await resolveFallback(boardID) {
            emit("authoring fallthrough route=\(fallback.route) streaming=y job=\(request.jobID)")
            let second = recorded(AuthoringRunner.Request(
                jobID: request.jobID, source: request.source, systemPrompt: request.systemPrompt,
                model: fallback.model, priorQuestions: request.priorQuestions,
                needsAnswer: request.needsAnswer, needsBase: request.needsBase, reader: request.reader,
                form: request.form, said: request.said,
                questionAtEnd: request.questionAtEnd, records: request.records, images: request.images,
                instructions: request.instructions
            ))
            return await ModelTrace.$fallbackFrom.withValue("refused") {
                await ModelTrace.$route.withValue(fallback.route) {
                    await runner(second, fallback.credential, fallback.authorize, onChunk)
                }
            }
        }

        return await authoringThroughAgent(request: request, boardID: boardID, refusal: result)
    }

    /// Last resort: the board's agent CLI writes the whole document in one non-streamed answer.
    private func authoringThroughAgent(
        request: AuthoringRunner.Request, boardID: UUID,
        refusal: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>
    ) async -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure> {
        emit("authoring fallthrough route=agent-cli streaming=n job=\(request.jobID)")
        let prompt = [
            request.systemPrompt,
            AuthoringRunner.userPrompt(for: request),
            "Answer with openui-lang only. No markdown, no commentary, no code fences.",
        ].joined(separator: "\n\n")
        let answer = await ModelTrace.$fallbackFrom.withValue("refused") {
            await ModelTrace.$purpose.withValue("author") {
                await askSession(boardID, prompt, island(of: request))
            }
        }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !answer.isEmpty else {
            emit("authoring fallthrough unavailable job=\(request.jobID)")
            return refusal
        }
        let (document, spoken, needs) = AuthoringRunner.split(answer)
        emit("authoring fallthrough wrote job=\(request.jobID) bytes=\(document.utf8.count)")
        return .success(AuthoringRunner.Outcome(text: document, spoken: spoken, needs: needs,
                                                stopReason: nil))
    }

    private func island(of request: AuthoringRunner.Request) -> String? {
        UUID(uuidString: request.jobID).flatMap { streams[$0]?.islandID }
    }

    /// One NEEDS round: ask the agent once and rerun the same request; a second `NEEDS:` is ignored so the island always lands.
    private func answeringNeeds(
        _ result: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>,
        request: AuthoringRunner.Request, boardID: UUID, credential: VoiceCredential,
        authorize: ModelCall.Authorize?, onChunk: @escaping @Sendable (String) -> Void
    ) async -> (result: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>, reruns: Int) {
        guard case let .success(outcome) = result, let needs = outcome.needs else { return (result, 0) }
        emit("authoring needs job=\(request.jobID) question=\(needs.prefix(80))")

        guard let answer = await askSession(boardID, needs, island(of: request))?
            .trimmingCharacters(in: .whitespacesAndNewlines), !answer.isEmpty else {
            // Nobody answered: the first pass lands, one unit thinner.
            emit("authoring needs job=\(request.jobID) unanswered — landing the first pass")
            return (result, 0)
        }

        emit("authoring needs job=\(request.jobID) answered bytes=\(answer.utf8.count)")
        silence(request.jobID)
        // Every field of the first request carries over, or the second pass writes for a different reader.
        let second = recorded(AuthoringRunner.Request(
            jobID: request.jobID, source: request.source, systemPrompt: request.systemPrompt,
            model: request.model, priorQuestions: request.priorQuestions,
            needsAnswer: answer, reader: request.reader, form: request.form, said: request.said,
            questionAtEnd: request.questionAtEnd, records: request.records, images: request.images,
            instructions: request.instructions
        ))
        guard let answered = await limitingRepair(request, {
            await self.runner(second, credential, authorize, onChunk)
        }) else {
            return (result, 1)
        }
        let again = duplicateRefsRemoved(answered, jobID: request.jobID)
        // A failed second pass keeps the first pass's document.
        guard case .success = again else {
            emit("authoring needs job=\(request.jobID) second pass failed — landing the first")
            return (result, 1)
        }
        return (again, 1)
    }

    /// Non-amend NEEDS round: the first pass lands at once; the agent's answer is merged in later in one journaled update.
    private func landingThenAnsweringNeeds(
        _ first: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>, needs: String,
        request: AuthoringRunner.Request, boardID: UUID, credential: VoiceCredential,
        authorize: ModelCall.Authorize?, onChunk: @escaping @Sendable (String) -> Void
    ) async {
        emit("[canvas island-plan] authoring needs job=\(request.jobID) lands the first pass and asks in parallel"
             + " question=\(needs.prefix(80))")
        // One rerun for the author's mistakes; the NEEDS pass is the other (cap of two).
        let corrected = await fixingErrors(first, request: request, boardID: boardID, credential: credential,
                                           authorize: authorize, onChunk: onChunk, budget: 1)
        let landed: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>
        if case let .success(outcome) = corrected {
            let errors = Self.structuralErrors(in: outcome.text)
            landed = errors.isEmpty ? corrected : landingWhatRenders(outcome, errors: errors, jobID: request.jobID)
        } else {
            landed = corrected
        }
        guard let jobID = UUID(uuidString: request.jobID) else { return }
        let island = island(of: request)
        finish(jobID: jobID, result: landed)
        guard case let .success(firstPass) = landed else { return }

        guard let answer = await askSession(boardID, needs, island)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !answer.isEmpty else {
            emit("authoring needs job=\(request.jobID) unanswered — the first pass stays")
            return
        }
        emit("authoring needs job=\(request.jobID) answered bytes=\(answer.utf8.count)")
        guard let pass = landedPasses[jobID] else {
            emit("authoring needs job=\(request.jobID) island moved on — the first pass stays")
            return
        }
        landedPasses[jobID] = nil
        var stream = pass.stream
        stream.writer = makeWriter(jobID: jobID, boardID: stream.boardID, islandID: stream.islandID,
                                   fold: stream.fold, showing: false, watchesFirstContent: false)
        streams[jobID] = stream
        let second = recorded(AuthoringRunner.Request(
            jobID: request.jobID, source: request.source, systemPrompt: request.systemPrompt,
            model: request.model, priorQuestions: request.priorQuestions,
            needsAnswer: answer, needsBase: firstPass.text, reader: request.reader, form: request.form,
            said: request.said, questionAtEnd: request.questionAtEnd, records: request.records, images: request.images,
            instructions: request.instructions
        ))
        let answered = await limitingRepair(request) { await self.runner(second, credential, authorize, onChunk) }
        let applied: IslandAmendOps.Applied = if case let .success(outcome)? = answered {
            IslandAmendOps.addingSections(outcome.text, to: firstPass.text)
        } else {
            .notApplied(reason: "no_reply")
        }
        let text: String
        switch applied {
        case let .applied(added, sections, _, skipped):
            emit("authoring needs merged job=\(request.jobID) sections=\(sections.joined(separator: ","))"
                 + " skipped=\(skipped.joined(separator: ","))")
            text = added
        case let .notApplied(reason):
            emit("authoring needs job=\(request.jobID) second pass failed reason=\(reason)"
                 + " — the answer lands as its own section")
            text = Self.needsAnswerAdded(to: firstPass.text, question: needs, answer: answer)
        }
        // The second pass never changes what Canvas says.
        let merged = AuthoringRunner.Outcome(text: text, spoken: firstPass.spoken, stopReason: firstPass.stopReason)
        guard relanding(jobID: jobID, outcome: merged, replacing: firstPass.text, reason: "needs"),
              let job = jobs.first(where: { $0.id == jobID }) else { return }
        publish(.needsAnswered(IslandLanding(job: job, outcome: merged)))
    }

    /// The agent's answer as plain text in its own section at the end; the landed first pass is never rewritten.
    nonisolated static func needsAnswerAdded(to first: String, question: String, answer: String) -> String {
        var taken = Set(OpenUILang.statementIDs(in: first))
        func fresh(_ base: String) -> String {
            var id = base
            var n = 2
            while taken.contains(id) { id = base + String(n); n += 1 }
            taken.insert(id)
            return id
        }
        let sectionID = fresh("needsAnswer")
        let itemID = fresh("needsAnswerItem")
        let proseID = fresh("needsAnswerText")
        let oneLine = question.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        let title = oneLine.count > 80 ? String(oneLine.prefix(79)) + "…" : oneLine
        let appended = [
            OpenUILang.statement(proseID, "Prose(\(OpenUILang.string(answer)))"),
            OpenUILang.statement(
                itemID, "SectionItem(\(OpenUILang.string(itemID)), \(OpenUILang.string(title)), \(OpenUILang.list([proseID])))"),
            OpenUILang.statement(sectionID, "SectionBlock(\(OpenUILang.list([itemID])), true)"),
        ]

        var lines = first.components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        if let root = lines.firstIndex(where: { isCompleteRootCard($0) }) {
            lines[root] = rewritingRootList(lines[root]) { inserting([sectionID], beforeFollowUpsIn: $0) }
        }
        lines.append(contentsOf: appended)
        return lines.joined(separator: "\n")
    }

    /// One retry for undefined names and statements `root` never reaches; never on an amendment, which writes unrooted statements on purpose.
    private func fixingErrors(
        _ result: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>,
        request: AuthoringRunner.Request, boardID: UUID, credential: VoiceCredential,
        authorize: ModelCall.Authorize?, onChunk: @escaping @Sendable (String) -> Void,
        budget: Int
    ) async -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure> {
        // An amendment writes statements `root` does not name yet; `land` moves them in.
        if case .amend = request.source { return result }
        return await retryForErrors(result, request: request, boardID: boardID, credential: credential,
                                    authorize: authorize, onChunk: onChunk, budget: budget)
    }

    /// Called before any second pass over a showing island: the pass lands once, in `finish`.
    private func silence(_ jobID: String) {
        guard let id = UUID(uuidString: jobID), let stream = streams[id] else { return }
        stream.writer.silence { $0.buffer = "" }
    }

    /// The Island repair setting decides whether a model repairs; local repair always runs first.
    private func repairRoute(_ boardID: UUID, job: String, reason: String) async -> RepairRoute {
        let route = await resolveRepair(boardID)
        if case .off = route { emit("authoring repair model off job=\(job) reason=\(reason)") }
        return route
    }

    /// One model repair bounded by `repairLimit`; `nil` when the limit passed (task cancelled, request restored).
    /// A continuation, not a task group: a group would wait on a runner that ignores cancellation.
    private func limitingRepair(
        _ request: AuthoringRunner.Request,
        _ repair: @escaping @MainActor () async -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>
    ) async -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>? {
        final class Once {
            var continuation: CheckedContinuation<Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>?, Never>?
            @MainActor func resume(_ value: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>?) {
                continuation?.resume(returning: value)
                continuation = nil
            }
        }
        let once = Once()
        var work: Task<Void, Never>?
        var timer: Task<Void, Never>?
        let answer = await withCheckedContinuation { continuation in
            once.continuation = continuation
            let scope = TurnLedger.scope.map { $0.named("island_repair") }
            work = Task { @MainActor in
                once.resume(await TurnLedger.$scope.withValue(scope) { await repair() })
            }
            timer = Task { @MainActor in
                try? await sleepWithoutStalling(seconds: Self.repairLimit)
                guard !Task.isCancelled else { return }
                once.resume(nil)
            }
        }
        timer?.cancel()
        guard let answer else {
            work?.cancel()
            recorded(request)
            emit("authoring repair timed out job=\(request.jobID) after=\(Int(Self.repairLimit))s")
            TurnLedger.markScoped(.timedOut, part: "island_repair",
                                  reason: "repair_limit_\(Int(Self.repairLimit))s")
            return nil
        }
        return answer
    }

    /// Statement-name-to-reference repair belongs to the island's parser, which has the schemas.
    private func duplicateRefsRemoved(
        _ result: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>, jobID: String
    ) -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure> {
        guard case let .success(outcome) = result else { return result }
        let (text, duplicates) = Self.withoutDuplicateRefs(outcome.text)
        if duplicates > 0 { emit("authoring duplicate refs removed job=\(jobID) count=\(duplicates)") }
        guard duplicates > 0 else { return result }
        return .success(AuthoringRunner.Outcome(text: text, spoken: outcome.spoken, needs: outcome.needs,
                                                stopReason: outcome.stopReason))
    }

    /// Removes a list element another child of the same container already holds.
    nonisolated static func withoutDuplicateRefs(_ document: String) -> (text: String, count: Int) {
        var lines = document.components(separatedBy: "\n")
        var children: [String: Set<String>] = [:]
        for line in lines {
            guard let id = OpenUILang.statementID(of: line), children[id] == nil else { continue }
            children[id] = OpenUILang.referencedIDs(in: line).subtracting([id])
        }
        var memo: [String: Set<String>] = [:]
        func held(_ id: String) -> Set<String> {
            if let known = memo[id] { return known }
            var seen: Set<String> = []
            var frontier = Array(children[id] ?? [])
            while let next = frontier.popLast() {
                guard seen.insert(next).inserted else { continue }
                frontier.append(contentsOf: children[next] ?? [])
            }
            memo[id] = seen
            return seen
        }
        var removed = 0
        for index in lines.indices {
            guard let id = OpenUILang.statementID(of: lines[index]), let direct = children[id] else { continue }
            let shownElsewhere = direct.filter { child in
                direct.contains { other in
                    other != child && held(other).contains(child) && !held(child).contains(other)
                }
            }
            for child in shownElsewhere.sorted() {
                while let fixed = removingListElement(child, from: lines[index]) {
                    lines[index] = fixed
                    removed += 1
                }
            }
        }
        return removed == 0 ? (document, 0) : (lines.joined(separator: "\n"), removed)
    }

    /// Never touches text inside string literals.
    nonisolated private static func removingListElement(_ id: String, from line: String) -> String? {
        let chars = Array(line)
        guard let equals = chars.firstIndex(of: "=") else { return nil }
        var inside = false
        var escaped = false
        var index = equals + 1
        func isName(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
        while index < chars.count {
            let c = chars[index]
            if inside {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inside = false }
                index += 1
                continue
            }
            if c == "\"" { inside = true; index += 1; continue }
            guard isName(c), index == 0 || !isName(chars[index - 1]) else { index += 1; continue }
            var end = index
            while end < chars.count, isName(chars[end]) { end += 1 }
            defer { index = end }
            guard String(chars[index..<end]) == id else { continue }
            var before = index - 1
            while before > equals, chars[before] == " " { before -= 1 }
            var after = end
            while after < chars.count, chars[after] == " " { after += 1 }
            guard before > equals, after < chars.count,
                  "[,".contains(chars[before]), ",]".contains(chars[after]) else { continue }
            var out = chars
            if chars[after] == "," {
                var through = after + 1
                while through < chars.count, chars[through] == " " { through += 1 }
                out.removeSubrange(index..<through)
            } else if chars[before] == "," {
                out.removeSubrange(before..<end)
            } else {
                out.removeSubrange(index..<end)
            }
            return String(out)
        }
        return nil
    }

    /// Without a complete root, writes `root = Card([...])` over the whole statements nothing names, header first.
    nonisolated static func rebuildingRoot(_ document: String) -> String {
        let lines = document.components(separatedBy: "\n")
        guard !lines.contains(where: { isCompleteRootCard($0) }) else { return document }
        let kept = lines.filter { OpenUILang.statementID(of: $0) != "root" }
        let whole = kept.map { $0.trimmingCharacters(in: .whitespaces) }.filter(isWhole)
        let named = whole.reduce(into: Set<String>()) { named, line in
            named.formUnion(OpenUILang.referencedIDs(in: line).subtracting([OpenUILang.statementID(of: line)!]))
        }
        let tops = whole.filter { !named.contains(OpenUILang.statementID(of: $0)!) }
        guard !tops.isEmpty else { return document }
        let ids = tops.compactMap { OpenUILang.statementID(of: $0) }
        let headers = tops.filter(isHeader).compactMap { OpenUILang.statementID(of: $0) }
        let followUps = ids.filter(followUpIDs.contains)
        let rest = ids.filter { !headers.contains($0) && !followUps.contains($0) }
        let row = inserting(rest, beforeFollowUpsIn: headers + followUps)
        return (["root = Card([\(row.joined(separator: ", "))])"] + kept).joined(separator: "\n")
    }

    nonisolated private static func isHeader(_ line: String) -> Bool {
        line.split(separator: "=", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces)
            .hasPrefix("CardHeader(") ?? false
    }

    /// Each unnamed statement joins `root`'s row; any still unreachable (a cycle) is dropped.
    nonisolated static func fixingInCode(_ document: String) -> String {
        let shown = showingUnreachable(rebuildingRoot(document))
        let left = Set(errors(in: shown).unshown)
        guard !left.isEmpty else { return shown }
        return shown.components(separatedBy: "\n")
            .filter { OpenUILang.statementID(of: $0).map { !left.contains($0) } ?? true }
            .joined(separator: "\n")
    }

    private func islandID(ofJob jobID: String) -> String {
        UUID(uuidString: jobID).flatMap { id in jobs.first(where: { $0.id == id })?.islandID } ?? jobID
    }

    private func retryForErrors(
        _ result: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>,
        request: AuthoringRunner.Request, boardID: UUID, credential: VoiceCredential,
        authorize: ModelCall.Authorize?, onChunk: @escaping @Sendable (String) -> Void,
        budget: Int
    ) async -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure> {
        guard case let .success(original) = result else { return result }
        // Unshown statements and a swallowed next statement are fixed in code before any model sees them.
        let mended = Self.mendingStructure(original.text)
        if mended.count > 0 {
            emit("authoring structure mended in code job=\(request.jobID) lines=\(mended.count)")
        }
        let unshownBefore = Self.errors(in: mended.text).unshown
        let fixedText = Self.fixingInCode(mended.text)
        let outcome = fixedText == original.text ? original
            : AuthoringRunner.Outcome(text: fixedText, spoken: original.spoken, needs: original.needs,
                                      stopReason: original.stopReason)
        let result: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure> = .success(outcome)
        if !unshownBefore.isEmpty {
            emit("authoring unshown fixed in code job=\(request.jobID) count=\(unshownBefore.count)")
        }
        let found = Self.errors(in: outcome.text)
        let structural = Self.structuralErrors(in: outcome.text)
        guard !found.undefined.isEmpty || !structural.isEmpty else { return result }
        emit("authoring errors job=\(request.jobID)"
             + " undefined=\(found.undefined.count) unshown=\(found.unshown.count)"
             + (structural.isEmpty ? "" : " structural=\(structural.joined(separator: "; "))"))
        guard budget > 0 else { return result }

        let repair = await repairRoute(boardID, job: request.jobID, reason: "structure")
        if case .off = repair {
            emit("authoring repair off job=\(request.jobID)")
            // Local repair ran above; what parses lands.
            if !structural.isEmpty {
                return landingWhatRenders(outcome, errors: structural, jobID: request.jobID)
            }
            return result
        }
        var lines: [String] = []
        if !found.undefined.isEmpty { lines.append("- undefined: \(found.undefined.joined(separator: ", "))") }
        if !found.unshown.isEmpty { lines.append("- never shown: \(found.unshown.joined(separator: ", "))") }
        lines.append(contentsOf: structural.map { "- \($0)" })
        lines.append("Previous generation:\n\(outcome.text.prefix(8_000))")
        silence(request.jobID)
        let answer: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>?
        if case let .route(repair) = repair {
            emit("authoring repair route=\(repair.route) model=\(repair.model) job=\(request.jobID)")
            ChatReplayBoards.shared.authoringRepairStarted(board: boardID)
            let second = AuthoringRunner.Request(
                jobID: request.jobID, source: request.source, systemPrompt: request.systemPrompt,
                model: repair.model, priorQuestions: request.priorQuestions,
                needsAnswer: request.needsAnswer, needsBase: request.needsBase, reader: request.reader,
                form: request.form, said: request.said,
                errors: lines.joined(separator: "\n"), questionAtEnd: request.questionAtEnd, records: request.records, images: request.images,
                instructions: request.instructions
            )
            answer = await limitingRepair(request) {
                await ModelTrace.$route.withValue(repair.route) {
                    await self.runner(self.recorded(second), repair.credential, repair.authorize, onChunk)
                }
            }
        } else {
            let errors = lines.joined(separator: "\n")
            answer = await limitingRepair(request) {
                await self.runAgain(request, errors: errors, credential: credential, authorize: authorize,
                                    onChunk: onChunk)
            }
        }
        guard let answer else {
            if !structural.isEmpty {
                return landingWhatRenders(outcome, errors: structural, jobID: request.jobID)
            }
            return result
        }
        let again = duplicateRefsRemoved(answer, jobID: request.jobID)
        // A failed second pass keeps the document that rendered.
        guard case let .success(fixed) = again else {
            emit("authoring errors job=\(request.jobID) second pass failed — landing the first")
            if !structural.isEmpty {
                return landingWhatRenders(outcome, errors: structural, jobID: request.jobID)
            }
            return result
        }
        // A repair replaces a whole first pass only when it is better.
        if structural.isEmpty, let rejected = Self.repairRejection(fixed, replacing: outcome.text) {
            emit("authoring repair rejected id=\(islandID(ofJob: request.jobID)) reason=\(rejected)")
            return result
        }
        let still = Self.errors(in: fixed.text)
        let stillStructural = Self.structuralErrors(in: fixed.text)
        if !still.undefined.isEmpty || !still.unshown.isEmpty || !stillStructural.isEmpty {
            emit("authoring errors remain job=\(request.jobID)")
            if structural.isEmpty {
                emit("authoring repair did not improve job=\(request.jobID) — landing the first")
                return result
            }
        }
        if !stillStructural.isEmpty {
            if Self.droppingBroken(fixed.text) != nil {
                return landingWhatRenders(fixed, errors: stillStructural, jobID: request.jobID)
            }
            return landingWhatRenders(outcome, errors: structural, jobID: request.jobID)
        }
        return again
    }

    /// A render-error retry re-runs the last pass, so NEEDS answers and corrections are kept.
    @discardableResult
    private func recorded(_ request: AuthoringRunner.Request) -> AuthoringRunner.Request {
        if let jobID = UUID(uuidString: request.jobID) { openRequests[jobID] = request }
        return request
    }

    /// The one place that decides what a rerun carries.
    private func runAgain(
        _ request: AuthoringRunner.Request, errors: String, credential: VoiceCredential,
        authorize: ModelCall.Authorize?, onChunk: @escaping @Sendable (String) -> Void
    ) async -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure> {
        await runner(
            recorded(AuthoringRunner.Request(
                jobID: request.jobID, source: request.source, systemPrompt: request.systemPrompt,
                model: request.model, priorQuestions: request.priorQuestions,
                needsAnswer: request.needsAnswer, needsBase: request.needsBase, reader: request.reader,
                form: request.form, said: request.said, errors: errors,
                questionAtEnd: request.questionAtEnd, records: request.records, images: request.images,
                instructions: request.instructions
            )),
            credential, authorize, onChunk
        )
    }

    // MARK: - Render errors from the island

    /// Only errors that exist once the island lays the figure out; parser errors are caught earlier.
    nonisolated public static func isFigureError(_ line: String) -> Bool {
        line.contains("no node named") || line.contains("nothing in the figure is named")
            || line.contains("the figure has no edge") || line.contains("has been flattened")
            || line.contains("expects string but got component")
            || line.contains("expects boolean but got") || line.contains("missing required field")
            || line.contains("cannot be null")
            || line.contains("expects array but got component") || line.contains("a switch needs")
    }

    /// One retry with the island's render errors; never twice, never on an amendment. A failed retry changes nothing.
    /// Uses the latest job entry: the first one would reland the original over an amendment.
    @discardableResult
    public func fixingRenderErrors(islandID: String, errors: [String]) async -> Bool {
        let figure = errors.filter(Self.isFigureError)
        guard !figure.isEmpty,
              let job = jobs.last(where: { $0.islandID == islandID }),
              !renderRetried.contains(job.id),
              let pass = landedPasses[job.id],
              let credential = credential() else { return false }
        // Never fires: `landedPasses` holds only non-amend passes. States the rule here.
        if case .amend = pass.request.source { return false }
        if case .off = await repairRoute(pass.stream.boardID, job: pass.request.jobID, reason: "render") { return false }

        renderRetried.insert(job.id)
        landedPasses[job.id] = nil
        emit("authoring render errors job=\(pass.request.jobID) count=\(figure.count)")

        let jobID = job.id
        var stream = pass.stream
        stream.writer = makeWriter(jobID: jobID, boardID: stream.boardID, islandID: stream.islandID,
                                   fold: stream.fold, showing: false, watchesFirstContent: false)
        streams[jobID] = stream

        let onChunk: @Sendable (String) -> Void = { chunk in
            Task { @MainActor in self.ingest(jobID: jobID, chunk: chunk) }
        }
        let lines = figure.map { "- figure: \($0)" }.joined(separator: "\n")
        let authorizing = authorize()
        let answered = await limitingRepair(pass.request) {
            await self.runAgain(pass.request, errors: lines, credential: credential,
                                authorize: authorizing, onChunk: onChunk)
        }
        let again = answered.map { duplicateRefsRemoved($0, jobID: pass.request.jobID) }
        guard case let .success(outcome)? = again else {
            removeStream(jobID)
            openRequests.removeValue(forKey: jobID)
            emit("authoring render errors job=\(pass.request.jobID)"
                 + " second pass failed — keeping the first")
            return true
        }
        relanding(jobID: jobID, outcome: outcome, replacing: pass.text)
        return true
    }

    /// Swaps the corrected document onto the island in one journaled update, not through `finish`, so the answer is not announced twice.
    /// Only a better document (`repairRejection`) replaces the one showing; true when it landed.
    @discardableResult
    private func relanding(
        jobID: UUID, outcome: AuthoringRunner.Outcome, replacing first: String, reason: String = "render errors"
    ) -> Bool {
        if let rejected = Self.repairRejection(outcome, replacing: first) {
            openRequests.removeValue(forKey: jobID)
            let islandID = removeStream(jobID)?.islandID ?? jobID.uuidString
            emit("authoring repair rejected id=\(islandID) reason=\(rejected)")
            return false
        }
        openRequests.removeValue(forKey: jobID)
        guard let stream = removeStream(jobID),
              let index = jobs.firstIndex(where: { $0.id == jobID }) else { return false }
        guard let coordinator = registry.surface(for: stream.boardID) else {
            emit("authoring \(reason) id=\(stream.islandID) — board closed, nothing to land on")
            return false
        }
        let fixed = Self.withoutFollowUps(guarded(outcome, units: stream.units, jobID: jobID))
        // Follow-ups already added to this island stay.
        let text = AuthoringFollowUps.appending(
            followUpQuestions[jobID] ?? [],
            to: AuthoredTextSource.render(fixed.text, fold: stream.fold, video: videoStates[jobID]))
        coordinator.updateDocument(
            islandID: stream.islandID, journal: true, title: Self.cardHeaderTitle(in: fixed.text)
        ) {
            $0.text = text
            $0.status = .complete
            $0.spoken = fixed.spoken
        }
        jobs[index].state = .complete(spoken: fixed.spoken)
        emit("authoring \(reason) relanded id=\(stream.islandID) bytes=\(text.utf8.count)")
        return true
    }

    /// Undefined names and statements `root` never reaches (transitively), in document order.
    nonisolated static func errors(in document: String) -> (undefined: [String], unshown: [String]) {
        let lines = document.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var defined: [String] = []
        var names: [String: Set<String>] = [:]
        for line in lines {
            guard let id = OpenUILang.statementID(of: line) else { continue }
            if names[id] == nil { defined.append(id) }
            names[id, default: []].formUnion(OpenUILang.referencedIDs(in: line))
        }
        let known = Set(defined)
        let undefined = OpenUILang.referencedIDs(in: document)
            .subtracting(known).sorted()

        // A document with no root is a partial or a failure, not an author error.
        guard known.contains("root") else { return (undefined, []) }
        var reached: Set<String> = ["root"]
        var frontier = ["root"]
        while let id = frontier.popLast() {
            for child in names[id] ?? [] where reached.insert(child).inserted {
                frontier.append(child)
            }
        }
        return (undefined, defined.filter { !reached.contains($0) })
    }

    /// Why a repair must not replace the document on the island (`needs`, `no-root`, `undefined-refs:`), or `nil` when it may.
    nonisolated static func repairRejection(_ repair: AuthoringRunner.Outcome, replacing first: String) -> String? {
        if let needs = repair.needs, !needs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "needs"
        }
        let defined = OpenUILang.statementIDs(in: repair.text)
        guard defined.contains("root") else { return "no-root" }
        let found = errors(in: repair.text)
        guard !found.undefined.isEmpty else { return nil }
        let unshown = Set(found.unshown)
        let undefined = Set(found.undefined)
        var reachedUndefined: Set<String> = []
        for raw in repair.text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            guard let id = OpenUILang.statementID(of: line), !unshown.contains(id) else { continue }
            reachedUndefined.formUnion(OpenUILang.referencedIDs(in: line).intersection(undefined))
        }
        if !reachedUndefined.isEmpty {
            return "undefined-refs:" + reachedUndefined.sorted().joined(separator: ",")
        }
        func reachedCount(_ document: String) -> Int {
            Set(OpenUILang.statementIDs(in: document)).subtracting(errors(in: document).unshown).count
        }
        if reachedCount(repair.text) < reachedCount(first) {
            return "undefined-refs:" + found.undefined.joined(separator: ",")
        }
        return nil
    }

    /// Only completed answers reach here; streaming text may have open calls.
    nonisolated static func structuralErrors(in document: String) -> [String] {
        var issues: [String] = []
        let lines = document.split(separator: "\n", omittingEmptySubsequences: false)
        if !lines.contains(where: { isCompleteRootCard(String($0)) }) {
            issues.append("missing complete root = Card([...])")
        }
        for (index, raw) in lines.enumerated() {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            guard OpenUILang.statementID(of: line) != nil else {
                issues.append("line \(index + 1): not a valid statement")
                continue
            }
            let scanned = scan(line)
            if scanned.quoted || !scanned.open.isEmpty || scanned.malformed {
                issues.append("line \(index + 1): incomplete or unbalanced statement")
            }
        }
        return issues
    }

    nonisolated private static func scan(_ line: String) -> (quoted: Bool, open: [Character], malformed: Bool) {
        var stack: [Character] = []
        var quoted = false
        var escaped = false
        var malformed = false
        for character in line {
            if quoted {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
            } else {
                switch character {
                case "\"": quoted = true
                case "(", "[": stack.append(character)
                case ")": if stack.popLast() != "(" { malformed = true }
                case "]": if stack.popLast() != "[" { malformed = true }
                default: break
                }
            }
        }
        return (quoted, stack, malformed)
    }

    nonisolated private static func isWhole(_ line: String) -> Bool {
        guard OpenUILang.statementID(of: line) != nil else { return false }
        let scanned = scan(line)
        return !scanned.quoted && scanned.open.isEmpty && !scanned.malformed
    }

    /// `nil` when a closer already met the wrong opener.
    nonisolated private static func closing(_ text: String) -> String? {
        var text = text
        var scanned = scan(text)
        guard !scanned.malformed else { return nil }
        if !scanned.quoted {
            // A dangling separator before the closers would leave `f(a, )`.
            while let last = text.last, last == " " || last == "," { text.removeLast() }
            scanned = scan(text)
        }
        if scanned.quoted { text.append("\"") }
        for opener in scanned.open.reversed() { text.append(opener == "(" ? ")" : "]") }
        return text
    }

    /// Mends broken lines without a model: split at an embedded statement start, else close open strings and brackets, else drop trailing closers. A mend is kept only if every line passes.
    nonisolated static func mendingStructure(_ document: String) -> (text: String, count: Int) {
        var count = 0
        var out: [String] = []
        for line in document.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, OpenUILang.statementID(of: trimmed) != nil, !isWhole(trimmed),
                  let mended = mending(trimmed) else {
                out.append(line)
                continue
            }
            count += 1
            out.append(contentsOf: mended)
        }
        return count == 0 ? (document, 0) : (out.joined(separator: "\n"), count)
    }

    nonisolated private static func mending(_ line: String, depth: Int = 0) -> [String]? {
        if isWhole(line) { return [line] }
        guard depth < 8 else { return nil }
        let chars = Array(line)
        func isName(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
        func startsStatement(_ at: Int) -> Bool {
            guard at < chars.count, chars[at].isLetter || chars[at] == "_" else { return false }
            var i = at
            while i < chars.count, isName(chars[i]) { i += 1 }
            while i < chars.count, chars[i] == " " { i += 1 }
            guard i < chars.count, chars[i] == "=", i + 1 < chars.count, chars[i + 1] != "=" else { return false }
            i += 1
            while i < chars.count, chars[i] == " " { i += 1 }
            guard i < chars.count else { return false }
            if chars[i] == "[" { return true }
            guard chars[i].isUppercase else { return false }
            while i < chars.count, isName(chars[i]) { i += 1 }
            return i < chars.count && chars[i] == "("
        }
        if let equals = chars.firstIndex(of: "=") {
            var at = equals + 1
            while at < chars.count {
                defer { at += 1 }
                guard !isName(chars[at - 1]), startsStatement(at) else { continue }
                var head = String(chars[..<at])
                while let last = head.last, last == " " || last == "," { head.removeLast() }
                guard let closed = closing(head), isWhole(closed),
                      let rest = mending(String(chars[at...]).trimmingCharacters(in: .whitespaces),
                                         depth: depth + 1)
                else { continue }
                return [closed] + rest
            }
        }
        if let closed = closing(line), isWhole(closed) { return [closed] }
        var stripped = line
        while let last = stripped.last, last == ")" || last == "]" || last == " " { stripped.removeLast() }
        if stripped != line, let closed = closing(stripped), isWhole(closed) { return [closed] }
        return nil
    }

    /// Drops failing lines and the statements only they named; `nil` when no complete root is left.
    nonisolated static func droppingBroken(_ document: String) -> (text: String, dropped: [String])? {
        var lines = document.components(separatedBy: "\n")
        let broken = lines.indices.filter { index in
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            return !line.isEmpty && !isWhole(line)
        }
        guard !broken.isEmpty else { return nil }
        var dropped: [String] = []
        var namedByDropped: Set<String> = []
        var gone = broken
        while !gone.isEmpty {
            let removed = gone.map { lines[$0] }
            for index in gone.sorted(by: >) { lines.remove(at: index) }
            let ids = removed.compactMap { OpenUILang.statementID(of: $0) }
            dropped.append(contentsOf: ids)
            namedByDropped.formUnion(OpenUILang.referencedIDs(in: removed.joined(separator: "\n")))
            for id in ids {
                for index in lines.indices {
                    while let fixed = removingListElement(id, from: lines[index]) { lines[index] = fixed }
                }
            }
            let orphaned = Set(errors(in: lines.joined(separator: "\n")).unshown)
                .intersection(namedByDropped).subtracting(dropped)
            gone = lines.indices.filter { index in
                OpenUILang.statementID(of: lines[index]).map(orphaned.contains) ?? false
            }
        }
        let text = lines.joined(separator: "\n")
        guard structuralErrors(in: text).isEmpty else { return nil }
        return (text, dropped)
    }

    /// What parses lands; the error card only when nothing would render.
    private func landingWhatRenders(
        _ outcome: AuthoringRunner.Outcome, errors: [String], jobID: String
    ) -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure> {
        guard let partial = Self.droppingBroken(outcome.text) else {
            if let id = UUID(uuidString: jobID), let title = Self.cardHeaderTitle(in: outcome.text) {
                failedHeaderTitles[id] = title
            }
            return .failure(.invalidDocument(errors.joined(separator: "; ")))
        }
        emit("authoring partial render job=\(jobID) dropped=\(partial.dropped.joined(separator: ","))"
             + " errors=\(errors.joined(separator: "; "))")
        return .success(AuthoringRunner.Outcome(text: partial.text, spoken: outcome.spoken, needs: outcome.needs,
                                                stopReason: outcome.stopReason))
    }

    /// Only `.lookup` and `.work` jobs with a named PR or ticket look up earlier questions.
    private func anticipated(for source: AuthoringRunner.Request.Source,
                             boardID: UUID) -> (subject: String, questions: [PriorQuestion])? {
        let brief: String? = switch source {
        case let .lookup(brief: brief, detail: _, facts: _, terms: _, units: _,
                         mode: _, promise: _, usualAnswer: _, followUps: _): brief
        case let .work(brief: brief, debrief: _, units: _, detail: _, facts: _, terms: _,
                       mode: _, promise: _, usualAnswer: _, followUps: _): brief
        case .followUp, .amend, .voiceTurn: nil
        }
        guard let brief, let subject = CurrentState.subject(in: brief) else { return nil }
        return (subject, anticipate(boardID, subject))
    }

    /// Test seam: returns immediately for a finished or unknown job.
    public func wait(for jobID: UUID) async {
        await tasks[jobID]?.value
    }

    /// The turn's final plan put the answer on another island: the job stops and its minted island comes off. Returns whether a job was withdrawn.
    @discardableResult
    public func withdraw(jobID: UUID) -> Bool {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }), jobs[index].state == .running else { return false }
        tasks[jobID]?.cancel()
        openRequests[jobID] = nil
        voiceTurnJobs.remove(jobID)
        expandsOnFirstContent.remove(jobID)
        let stream = removeStream(jobID)
        if let stream, stream.minted {
            registry.surface(for: stream.boardID)?.removeIsland(islandID: stream.islandID)
        }
        jobs[index].state = .failed("withdrawn")
        emit("authoring withdrawn id=\(jobs[index].islandID) by the turn's final plan")
        return true
    }

    /// Clear Board: stops every running job on the board and drops kept re-author state. Returns how many stopped.
    @discardableResult
    public func stopJobs(onBoard boardID: UUID) -> Int {
        var stopped = 0
        for index in jobs.indices where jobs[index].boardID == boardID {
            let jobID = jobs[index].id
            tasks[jobID]?.cancel()
            videoTasks.removeValue(forKey: jobID)?.cancel()
            followUpTasks.removeValue(forKey: jobID)?.cancel()
            followUpQuestions[jobID] = nil
            videoStates[jobID] = nil
            landedPasses[jobID] = nil
            openRequests[jobID] = nil
            voiceTurnJobs.remove(jobID)
            expandsOnFirstContent.remove(jobID)
            removeStream(jobID)
            if jobs[index].state == .running {
                jobs[index].state = .failed("board cleared")
                stopped += 1
            }
        }
        if stopped > 0 { emit("authoring stopped jobs=\(stopped) board=\(boardID.uuidString.prefix(8)) reason=board clear") }
        return stopped
    }

    // MARK: - Streaming

    /// A chunk for a finished job is dropped: the runner's continuation is not queued behind main-actor hops.
    private func ingest(jobID: UUID, chunk: String) {
        guard streams[jobID] != nil else { return }
        if streams[jobID]?.firstChunkAt == nil { streams[jobID]?.firstChunkAt = clock() }
        streams[jobID]?.chunks += 1
        // Bound first: the first-content hook reaches back into `streams`.
        guard let writer = streams[jobID]?.writer else { return }
        writer.ingest(chunk)
    }

    /// Pushes are unjournaled. The `SPOKEN:` line stays in while streaming to avoid rescanning the buffer.
    /// The island counts as shown once its buffer has a block that renders, not on any byte.
    private func makeWriter(
        jobID: UUID, boardID: UUID, islandID: String, fold: (statements: [String], rootID: String)?,
        showing: Bool, watchesFirstContent: Bool
    ) -> StreamingIslandWriter<AuthoredTextSource> {
        StreamingIslandWriter(
            board: boardID, island: islandID,
            source: AuthoredTextSource(fold: fold, video: { [weak self] in self?.videoStates[jobID] }),
            surfaces: registry, showing: showing, clock: clock, scheduler: scheduler,
            onPushed: { [weak self] text in
                self?.emit("authoring push id=\(islandID) bytes=\(text.utf8.count)")
            },
            firstContent: watchesFirstContent
                ? .init(isReady: { Self.hasRenderedBlock($0.buffer) },
                        fire: { [weak self] text in self?.firstBlockShown(jobID: jobID, text: text) })
                : nil
        )
    }

    // MARK: - The voice's words

    /// How much of a reply the person has heard: not started, the characters heard so far, or all of it
    /// (the reply ended, was cut, or is not the one playing).
    public enum SpokenProgress: Sendable, Equatable {
        case notStarted
        case heard(Int)
        case finished
    }

    /// `nil` (no speech player) shows every sentence at once.
    @ObservationIgnored public var spokenProgress: (@MainActor (String) -> SpokenProgress)?
    /// A newer run on an island (an amendment) stops the older.
    @ObservationIgnored private var voiceWordsRuns: [String: UUID] = [:]
    /// How often the shown sentences are checked against the audio.
    nonisolated static let voiceWordsTick: TimeInterval = 0.2
    /// A reply whose audio has not started by then is shown whole.
    nonisolated static let voiceWordsWait: TimeInterval = 8
    /// Longest a model repair may run on any route; past it the request is cancelled and the job lands what it has.
    nonisolated static let repairLimit: TimeInterval = 20

    nonisolated static func replayStepLines(shownBefore: [String], recordedAnswer: String? = nil) -> String {
        var lines = [
            // A step's island listed items the chat never mentioned.
            "Use only the items, names and numbers that appear in this step's original reply from the chat"
                + (recordedAnswer?.isEmpty == false ? " (below)" : "")
                + ". Add nothing: no pull request, issue, file, person or number it does not name, even if you "
                + "know of others.",
            "Replay board: this island is one step of a past chat, replayed. When the material has structure, draw "
                + "it instead of writing prose: a flow diagram for how something works or where a flow breaks, two "
                + "columns side by side for before and after, a table for categories. At most two sentences of "
                + "prose on the island. Keep the title under 45 characters.",
            "Pick the form that fits the content. A process, or a path where something failed, is a Flow. A "
                + "journey that moves through stages in order is a Loop over that Flow, with one Frame for each hop. "
                + "Set tone \"warning\" on each box where something went wrong, and only there. On each FlowEdge, "
                + "carries names what travels on that arrow, in a few words (for example \"notes from another pull "
                + "request\"). Give each FlowNode a short, meaningful id that says what the box is (\"rerank\", "
                + "not \"n4\"), and name its statement with the same id (rerank = FlowNode(\"rerank\", …)). The "
                + "voice names the boxes by these ids.",
            "Put the figure first. Put the detail (numbers, times, scores, the reason for each stage) below the "
                + "figure on the same island, in a table or stats, not in the spoken words. The voice explains the "
                + "figure; the person reads the detail.",
        ]
        if let recordedAnswer, !recordedAnswer.isEmpty {
            lines.append("This step's original reply from the chat:\n" + String(recordedAnswer.prefix(8_000)))
        }
        if !shownBefore.isEmpty {
            lines.append("Already shown on this board by earlier steps; do not repeat these facts, show only what is "
                         + "new in this step: " + shownBefore.joined(separator: " "))
        }
        return lines.joined(separator: "\n")
    }

    nonisolated static func voiceTurnOutline(_ source: AuthoringRunner.Request.Source) -> String? {
        switch source {
        case let .voiceTurn(question: _, outline: outline, context: _),
             let .amend(existingDocument: _, question: _, anchorBlockID: _,
                        material: .voiceTurn(outline: outline, context: _)):
            outline
        default:
            nil
        }
    }

    /// The closing question removed; each sentence with its character offset in the reply.
    nonisolated static func voiceSentences(_ reply: String) -> [(text: String, offset: Int)] {
        let words = AuthoringRunner.droppingClosingQuestion(reply)
        var offset = 0
        return SpokenShape.sentences(in: words).map { sentence in
            defer { offset += sentence.count + 1 }
            return (sentence, offset)
        }
    }

    private func startVoiceWords(_ reply: String, boardID: UUID, islandID: String) {
        let sentences = Self.voiceSentences(reply)
        guard !sentences.isEmpty, let surface = registry.surface(for: boardID) else { return }
        let run = UUID()
        voiceWordsRuns[islandID] = run
        surface.updateDocument(islandID: islandID, journal: false, title: nil) { $0.voiceWords = nil }
        emit("[canvas island-plan] spoken block id=\(islandID) sentences=\(sentences.count)")
        tickVoiceWords(run: run, reply: reply, sentences: sentences, boardID: boardID, islandID: islandID,
                       shown: 0, startedAt: clock())
    }

    /// The last write is journaled only when no job is writing the island.
    private func tickVoiceWords(run: UUID, reply: String, sentences: [(text: String, offset: Int)],
                                boardID: UUID, islandID: String, shown: Int, startedAt: Date) {
        guard voiceWordsRuns[islandID] == run, let surface = registry.surface(for: boardID),
              surface.document[islandID]?.island?.document != nil else {
            if voiceWordsRuns[islandID] == run { voiceWordsRuns[islandID] = nil }
            return
        }
        var count: Int
        switch spokenProgress?(reply) ?? .finished {
        case .notStarted:
            count = clock().timeIntervalSince(startedAt) > Self.voiceWordsWait ? sentences.count : 0
        case let .heard(characters):
            count = max(1, sentences.filter { $0.offset <= characters }.count)
        case .finished:
            count = sentences.count
        }
        count = min(max(count, shown), sentences.count)
        let done = count == sentences.count
        if count != shown {
            let writing = jobs.contains { $0.islandID == islandID && $0.state == .running }
            let words = sentences.prefix(count).map(\.text).joined(separator: " ")
            surface.updateDocument(islandID: islandID, journal: done && !writing, title: nil) {
                $0.voiceWords = words
            }
        }
        guard !done else {
            voiceWordsRuns[islandID] = nil
            return
        }
        scheduler(Self.voiceWordsTick) { [weak self] in
            self?.tickVoiceWords(run: run, reply: reply, sentences: sentences, boardID: boardID,
                                 islandID: islandID, shown: count, startedAt: startedAt)
        }
    }

    private func firstBlockShown(jobID: UUID, text: String) {
        guard let stream = streams[jobID] else { return }
        emit("authoring first block id=\(stream.islandID) bytes=\(text.utf8.count)")
        streams[jobID]?.onFirstContent = nil
        streams[jobID]?.showsOnFirstContent = false
        contentShown(jobID: jobID, hook: stream.onFirstContent,
                     show: stream.showsOnFirstContent ? (stream.boardID, stream.islandID, stream.takesCamera) : nil)
    }

    /// Closes the writer so an armed trailing push finds nothing.
    @discardableResult
    private func removeStream(_ jobID: UUID) -> Stream? {
        let stream = streams.removeValue(forKey: jobID)
        stream?.writer.close()
        return stream
    }

    /// A finished line defining a non-root, non-header statement built by a call and named by another finished line.
    nonisolated static func hasRenderedBlock(_ buffer: String) -> Bool {
        // Reads the buffer the way the island does: a multi-line statement counts once it closes.
        let lines = OpenUILang.oneStatementPerLine(buffer, holdingOpenTail: true)
            .split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
        let referenced = OpenUILang.referencedIDs(in: lines.joined(separator: "\n"))
        return lines.contains { line in
            guard let id = OpenUILang.statementID(of: line), id != "root", referenced.contains(id),
                  let equals = line.firstIndex(of: "=") else { return false }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard let first = value.first, first.isUppercase, value.contains("(") else { return false }
            return !value.hasPrefix("CardHeader(")
        }
    }

    private func contentShown(
        jobID: UUID, hook: (@MainActor (Job) -> Void)?, show: (boardID: UUID, islandID: String, takeCamera: Bool)? = nil
    ) {
        if let show, let coordinator = registry.surface(for: show.boardID) {
            emit("authoring show new island id=\(show.islandID)")
            coordinator.show(Address(surface: show.islandID), takeCamera: show.takeCamera)
        }
        if expandsOnFirstContent.remove(jobID) != nil, let job = jobs.first(where: { $0.id == jobID }),
           let coordinator = registry.surface(for: job.boardID) {
            let expanded = coordinator.expandIsland(job.islandID)
            emit("skill island expanded id=\(job.islandID) expanded=\(expanded)")
        }
        guard let hook, let job = jobs.first(where: { $0.id == jobID }) else { return }
        hook(job)
    }

    /// Old footer id: `amended` strips it from both sides. Nothing writes one.
    nonisolated static let spokenFooterID = "spokenAloudFooter"

    /// A line that has not closed its call is not a root line. Same test as `WorkingDocumentBuilder.combine`.
    nonisolated private static func isCompleteRootCard(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let equals = trimmed.firstIndex(of: "="),
              trimmed[trimmed.startIndex..<equals].trimmingCharacters(in: .whitespaces) == "root"
        else { return false }
        let call = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        return call.hasPrefix("Card([") && call.contains("]") && call.hasSuffix(")")
    }

    /// The footer's id goes last; an empty list takes no separator.
    nonisolated private static func appending(_ id: String, toRootLine line: String) -> String {
        guard let close = line.lastIndex(of: "]") else { return line }
        let before = String(line[..<close])
        let separator = before.trimmingCharacters(in: .whitespaces).hasSuffix("[") ? "" : ", "
        return before + separator + id + String(line[close...])
    }

    private func startVideo(_ video: VideoBrief, jobID: UUID, renderer: @escaping VideoRenderer) {
        videoStates[jobID] = .pending(video)
        videoTasks[jobID] = Task { [weak self] in
            let result = await renderer(video)
            guard !Task.isCancelled else { return }
            self?.videoFinished(jobID: jobID, result: result)
        }
        emit("video start job=\(jobID.uuidString.lowercased()) title=\(video.title.prefix(60))")
    }

    /// Adds a video to a job that started without one; a landed job is patched. Returns `false` when there is no renderer, the job is unknown or failed, or it already has a video.
    @discardableResult
    public func attachVideo(jobID: UUID, brief: VideoBrief) -> Bool {
        guard let videoRenderer else {
            emit("video attach skipped job=\(jobID.uuidString.lowercased()) — no renderer")
            return false
        }
        guard let job = jobs.first(where: { $0.id == jobID }) else {
            emit("video attach skipped job=\(jobID.uuidString.lowercased()) — unknown job")
            return false
        }
        if case .failed = job.state {
            emit("video attach skipped job=\(jobID.uuidString.lowercased()) — job failed")
            return false
        }
        guard videoStates[jobID] == nil else {
            emit("video attach skipped job=\(jobID.uuidString.lowercased()) — already has a video")
            return false
        }
        let video = brief.assigned(to: jobID)
        streams[jobID]?.video = video
        startVideo(video, jobID: jobID, renderer: videoRenderer)
        if let state = videoStates[jobID] { patchLanded(jobID: jobID, state: state) }
        return true
    }

    public func waitForVideo(jobID: UUID) async {
        await videoTasks[jobID]?.value
    }

    /// Only once landed: while streaming, `finish` embeds the state with its completion write.
    private func patchLanded(jobID: UUID, state: IslandVideoBlock.State) {
        guard streams[jobID] == nil,
              let job = jobs.first(where: { $0.id == jobID }),
              case .complete = job.state,
              let coordinator = registry.surface(for: job.boardID) else { return }
        coordinator.updateDocument(islandID: job.islandID, journal: true, title: nil) {
            $0.text = IslandVideoBlock.applying(state, to: $0.text)
        }
    }

    /// A targeted journaled patch: authoring never re-runs for a video.
    private func videoFinished(
        jobID: UUID, result: Result<VideoAsset, VideoRenderFailure>
    ) {
        videoTasks[jobID] = nil
        guard let current = videoStates[jobID] else { return }
        let brief: VideoBrief
        switch current {
        case let .pending(value), let .ready(value, _), let .failed(value, _): brief = value
        }
        let state: IslandVideoBlock.State
        switch result {
        case let .success(asset):
            state = .ready(brief, asset)
            emit("video finish job=\(jobID.uuidString.lowercased()) failed=false")
        case let .failure(failure):
            let reason: String
            switch failure {
            case .unavailable: reason = "No unattended renderer is configured."
            case let .failed(message): reason = message
            }
            state = .failed(brief, reason)
            emit("video finish job=\(jobID.uuidString.lowercased()) failed=true reason=\(reason.prefix(80))")
        }
        videoStates[jobID] = state
        patchLanded(jobID: jobID, state: state)
    }

    // MARK: - Finishing

    /// The one journaled write of a job's life. Drops the stream first so a scheduled push cannot regress the document.
    private func finish(jobID: UUID, result: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>) {
        // Removed before any early return, so a job that never lands cannot leak a request.
        let lastRequest = openRequests.removeValue(forKey: jobID)
        let failedHeaderTitle = failedHeaderTitles.removeValue(forKey: jobID)
        guard var stream = removeStream(jobID),
              let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        // Taken off so a render-error retry of this pass cannot fire it again.
        let firstContent = stream.onFirstContent
        stream.onFirstContent = nil
        let firstShow = stream.showsOnFirstContent
            ? (boardID: stream.boardID, islandID: stream.islandID, takeCamera: stream.takesCamera) : nil
        stream.showsOnFirstContent = false
        guard let coordinator = registry.surface(for: stream.boardID) else {
            landedPasses[jobID] = nil
            emit("authoring finish id=\(stream.islandID) — board closed, nothing to land on")
            return
        }
        // Kept for a render-error retry; dropped only when the retry fires or the board closes (the page never reports a good render).
        if case let .success(landed) = result, stream.amend == nil, let lastRequest {
            landedPasses[jobID] = (request: lastRequest, stream: stream, text: landed.text)
        }
        emitTiming(stream, result: result)

        switch result {
        case let .success(authored):
            saveRawOutput(stream.buffer.isEmpty
                              ? authored.text + "\nSPOKEN: " + authored.spoken : stream.buffer,
                          islandID: stream.islandID, amend: stream.amend != nil)
            var outcome = guarded(authored, units: stream.units, jobID: jobID)
            emitOverlap(stream, outcome: outcome, parentIslandID: jobs[index].parentIslandID)
            if let amend = stream.amend {
                // A follow-up block the amendment adds is stripped; an existing one stays.
                outcome = Self.withoutFollowUps(
                    outcome, keeping: Set(OpenUILang.statementIDs(in: amend.previousText)))
                land(amend, jobID: jobID, index: index, stream: stream,
                     coordinator: coordinator, outcome: outcome)
                contentShown(jobID: jobID, hook: firstContent, show: firstShow)
                return
            }
            // Follow-ups come from their own call, never the author.
            let before = outcome.text
            outcome = Self.withoutFollowUps(outcome)
            if outcome.text != before { emit("authoring follow-ups stripped id=\(stream.islandID)") }
            if notMintingNearCopy(jobID: jobID, index: index, stream: stream,
                                  coordinator: coordinator, outcome: outcome) {
                return
            }
            let sized = IslandProportion.apply(outcome.text, islandID: stream.islandID, boardID: jobs[index].boardID)
            if let line = sized.line { emit(line + " id=\(stream.islandID)") }
            let shown = Self.showingUnreachable(sized.text)
            if shown != sized.text { emit("authoring unshown appended id=\(stream.islandID)") }
            let text = AuthoredTextSource.render(shown, fold: stream.fold, video: videoStates[jobID])
            // The island takes the answer's `CardHeader` title, in the same journaled write.
            coordinator.updateDocument(
                islandID: stream.islandID, journal: true, title: Self.cardHeaderTitle(in: outcome.text)
            ) {
                $0.text = text
                $0.status = .complete
                $0.spoken = outcome.spoken
            }
            jobs[index].state = .complete(spoken: outcome.spoken)
            emit("authoring finish id=\(stream.islandID) failed=false bytes=\(text.utf8.count)")
            voiceTurnLanded(index, on: coordinator)
            contentShown(jobID: jobID, hook: firstContent, show: firstShow)
            noteLanded(jobs[index], stream: stream, outcome: outcome)
            publish(.landed(IslandLanding(job: jobs[index], outcome: outcome)))
            if let lastRequest {
                startFollowUps(jobID: jobID, stream: stream, document: shown, source: lastRequest.source)
            }

        case let .failure(failure):
            let reason = Self.describe(failure)
            // An island minted under the raw transcript takes the author's subject even when nothing renders.
            coordinator.updateDocument(islandID: stream.islandID, journal: true,
                                       title: stream.amend == nil ? failedHeaderTitle : nil) {
                $0.status = .failed(reason: reason)
                if let amend = stream.amend {
                    // A failed amendment writes back the document it started from, unless a newer amendment landed meanwhile. `revision` is still the stored one here.
                    if $0.revision == amend.previousRevision {
                        $0.text = amend.previousText
                    }
                } else if let fold = stream.fold {
                    // Failure on the working island: the reason goes under the timeline and the half-written buffer goes.
                    $0.text = WorkingDocumentBuilder.combine(
                        document: Self.failureDocument(reason), fold: fold
                    )
                } else if case .invalidDocument = failure {
                    // Replace a malformed streamed draft with a valid failure card.
                    $0.text = Self.failureDocument(reason)
                } else if $0.text.isEmpty {
                    // A blank island would read as "still thinking".
                    $0.text = IslandDocument.interruptedText
                }
            }
            jobs[index].state = .failed(reason)
            voiceTurnJobs.remove(jobs[index].id)
            emit("authoring finish id=\(stream.islandID) failed=true \(reason)")
            publish(.failed(IslandFailure(job: jobs[index], reason: reason)))
        }
    }

    nonisolated private static func withoutFollowUps(
        _ outcome: AuthoringRunner.Outcome, keeping: Set<String> = []
    ) -> AuthoringRunner.Outcome {
        let text = AuthoringFollowUps.stripping(outcome.text, keeping: keeping)
        guard text != outcome.text else { return outcome }
        return AuthoringRunner.Outcome(text: text, spoken: outcome.spoken, needs: outcome.needs,
                                       stopReason: outcome.stopReason)
    }

    /// A follow-up click that re-emits at least 80% of its parent's statements is taken off the board. Returns whether that happened.
    private func notMintingNearCopy(jobID: UUID, index: Int, stream: Stream,
                                    coordinator: any IslandSurface,
                                    outcome: AuthoringRunner.Outcome) -> Bool {
        guard let parent = stream.followUpParent, stream.minted else {
            return false
        }
        let overlap = AuthoringOverlap.count(parent: parent, authored: outcome.text)
        guard overlap.nearCopy else { return false }
        coordinator.removeIsland(islandID: stream.islandID)
        landedPasses[jobID] = nil
        voiceTurnJobs.remove(jobID)
        jobs[index].state = .failed("near copy of its parent")
        emit("authoring near copy not minted id=\(stream.islandID)"
             + " same_statements=\(overlap.same)/\(overlap.parentTotal)")
        return true
    }

    // MARK: - Follow-up questions

    public func waitForFollowUps(jobID: UUID) async {
        await followUpTasks[jobID]?.value
    }

    /// Up to three likely next questions after a landing, on the "Island repair" route; Off makes no call.
    private func startFollowUps(jobID: UUID, stream: Stream, document: String,
                                source: AuthoringRunner.Request.Source) {
        guard let followUpRunner else { return }
        // An island with its own questions section gets no second list.
        if document.contains("Part(\"questions\"") {
            emit("authoring follow-ups skipped job=\(jobID.uuidString) reason=island has its own questions section")
            return
        }
        let boardID = stream.boardID
        followUpTasks[jobID] = Task { @MainActor in
            let model: String
            let routeCredential: VoiceCredential
            let routeAuthorize: ModelCall.Authorize?
            var strongRoute: String?
            switch await self.resolveRepair(boardID) {
            case .off:
                self.emit("authoring follow-ups off job=\(jobID.uuidString)")
                return
            case .authorModel:
                guard let credential = self.credential() else { return }
                (model, routeCredential, routeAuthorize) = (stream.model, credential, self.authorize())
            case let .route(route):
                (model, routeCredential, routeAuthorize) = (route.model, route.credential, route.authorize)
                strongRoute = "\(route.route)/\(route.model)"
            }
            let inputs = Self.followUpInputs(source)
            let knowledge = self.knowledgeSummary?(boardID)
            func request(model: String) -> AuthoringRunner.Request {
                AuthoringRunner.Request(
                    jobID: "\(jobID.uuidString)-followups", source: source,
                    systemPrompt: AuthoringFollowUps.instruction, model: model,
                    userPromptOverride: AuthoringFollowUps.userPrompt(
                        document: document, question: inputs.question, conversation: inputs.conversation,
                        knowledge: knowledge, hints: inputs.hints))
            }
            func send(_ request: AuthoringRunner.Request, _ credential: VoiceCredential,
                      _ authorize: ModelCall.Authorize?) async
                -> Result<AuthoringRunner.Outcome, AuthoringRunner.Failure> {
                await TurnLedger.$scope.withValue(TurnLedger.scope.map { $0.named("follow_ups") }) {
                    await ModelTrace.$purpose.withValue("follow_ups") {
                        await followUpRunner(request, credential, authorize, { _ in })
                    }
                }
            }
            self.emit("authoring follow-ups start job=\(jobID.uuidString) model=\(model)")
            var result = await send(request(model: model), routeCredential, routeAuthorize)
            // A route failure on the strong route is retried once on the author's route.
            if case let .failure(failure) = result, Self.isRouteFailure(failure), let strongRoute,
               let credential = self.credential() {
                self.emit("authoring follow-ups strong route failed route=\(strongRoute) "
                          + "— falling back to author route model=\(stream.model) job=\(jobID.uuidString)")
                result = await send(request(model: stream.model), credential, self.authorize())
            }
            guard case let .success(answer) = result else {
                self.emit("authoring follow-ups failed job=\(jobID.uuidString)")
                return
            }
            let questions = AuthoringFollowUps.parse(answer.text)
            guard !questions.isEmpty else {
                self.emit("authoring follow-ups none job=\(jobID.uuidString)")
                return
            }
            self.followUpQuestions[jobID] = questions
            guard let job = self.jobs.first(where: { $0.id == jobID }), case .complete = job.state,
                  let coordinator = self.registry.surface(for: job.boardID) else { return }
            coordinator.updateDocument(islandID: job.islandID, journal: true, title: nil) {
                $0.text = AuthoringFollowUps.appending(questions, to: AuthoringFollowUps.stripping($0.text))
            }
            self.emit("authoring follow-ups added job=\(jobID.uuidString) count=\(questions.count)")
        }
    }

    nonisolated static func isRouteFailure(_ failure: AuthoringRunner.Failure) -> Bool {
        switch failure {
        case .http, .transport, .refused: return true
        case .empty, .invalidDocument, .cancelled: return false
        }
    }

    nonisolated static func followUpInputs(_ source: AuthoringRunner.Request.Source)
        -> (question: String, hints: [String], conversation: [String]) {
        switch source {
        case let .lookup(brief, _, _, _, _, _, _, _, followUps): return (brief, followUps, [])
        case let .work(brief, _, _, _, _, _, _, _, _, followUps): return (brief, followUps, [])
        case let .voiceTurn(question, _, context):
            let turns = context.conversation.suffix(6).map { turn -> String in
                let who = switch turn.role {
                case .user: "Person"
                case .assistant: "Voice"
                case .context: "Bicycle"
                }
                return "\(who): \(turn.text)"
            }
            return (question, [], turns)
        case let .followUp(question, _, _): return (question, [], [])
        case let .amend(_, question, _, _): return (question, [], [])
        }
    }

    /// Trace only. `ttfb_ms` is -1 when no chunk streamed.
    private func emitTiming(_ stream: Stream, result: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>) {
        let now = clock()
        let started = stream.startedAt ?? now
        let totalMS = Int(now.timeIntervalSince(started) * 1000)
        let ttfbMS = stream.firstChunkAt.map { Int($0.timeIntervalSince(started) * 1000) } ?? -1
        let streamSeconds = stream.firstChunkAt.map { now.timeIntervalSince($0) } ?? 0
        let rate = streamSeconds > 0 ? Double(stream.chunks) / streamSeconds : 0
        let outBytes: Int
        if case let .success(outcome) = result, stream.buffer.isEmpty {
            outBytes = outcome.text.utf8.count
        } else {
            outBytes = stream.buffer.utf8.count
        }
        emit("authoring timing id=\(stream.islandID) source=\(stream.sourceKind) ttfb_ms=\(ttfbMS)"
             + " total_ms=\(totalMS) out_bytes=\(outBytes) chunks=\(stream.chunks)"
             + " chunks_per_s=\(String(format: "%.1f", rate))")
    }

    /// Trace only: how much the document repeats the one it was written from.
    private func emitOverlap(_ stream: Stream, outcome: AuthoringRunner.Outcome, parentIslandID: String?) {
        let parentText: String
        let parentID: String
        let isFollowUp: Bool
        if let amend = stream.amend {
            parentText = amend.previousText
            parentID = stream.islandID
            isFollowUp = false
        } else if let followUpParent = stream.followUpParent {
            parentText = followUpParent
            parentID = parentIslandID ?? "none"
            isFollowUp = true
        } else {
            return
        }
        let overlap = AuthoringOverlap.count(parent: parentText, authored: outcome.text)
        emit("authoring overlap id=\(stream.islandID) parent=\(parentID) source=\(stream.sourceKind)"
             + " same_statements=\(overlap.same)/\(overlap.parentTotal)"
             + " new_statements=\(overlap.new) changed_statements=\(overlap.changed)"
             + (isFollowUp && overlap.nearCopy ? " near_copy=true" : ""))
    }

    /// Applies the deterministic guards once before any landing, so the voice speaks the same sentence the document records.
    private func guarded(_ outcome: AuthoringRunner.Outcome, units: [LookupUnit],
                         jobID: UUID) -> AuthoringRunner.Outcome {
        let text = AuthoringRunner.strippingStepNumbers(outcome.text)
        var spoken = outcome.spoken
        if !units.isEmpty,
           let violation = AuthoringRunner.spokenViolation(in: outcome.spoken, units: units) {
            spoken = AuthoringRunner.guardedSpoken(outcome.spoken, units: units)
            emit("authoring spoken replaced job=\(jobID.uuidString) "
                 + "reason=\(violation.reason) \(violation.token)")
        }
        guard text != outcome.text || spoken != outcome.spoken else { return outcome }
        return AuthoringRunner.Outcome(text: text, spoken: spoken, needs: outcome.needs,
                                       stopReason: outcome.stopReason)
    }

    // MARK: - Landing an amendment

    /// A voice turn's island becomes the next turn's default subject, only once the write succeeded.
    private func voiceTurnLanded(_ index: Int, on coordinator: any IslandSurface) {
        guard voiceTurnJobs.remove(jobs[index].id) != nil else { return }
        coordinator.voiceTurnWrote(jobs[index].islandID)
    }

    private func land(
        _ amend: Stream.Amend, jobID: UUID, index: Int, stream: Stream,
        coordinator: any IslandSurface, outcome: AuthoringRunner.Outcome
    ) {
        guard let amended = Self.amended(
            previous: amend.previousText, model: outcome.text,
            anchorBlockID: amend.anchorBlockID, sectionAtEnd: amend.appendsSection,
            question: amend.question, islandID: stream.islandID, promptChars: amend.promptChars,
            trace: { self.emit($0) }
        ) else {
            // The model added nothing: restore the card if something else moved it, unjournaled.
            if coordinator.document[stream.islandID]?.island?.document?.text != amend.previousText {
                coordinator.updateDocument(islandID: stream.islandID, journal: false, title: nil) {
                    $0.text = amend.previousText
                }
            }
            // The writer stopped on a question nobody answered: the person is told nothing was added, and why.
            if let needs = outcome.needs {
                let reason = "Nothing was added to the island, because the board does not have what it needs: " + needs
                jobs[index].state = .failed(reason)
                voiceTurnJobs.remove(jobs[index].id)
                emit("authoring finish id=\(stream.islandID) failed=true amended=false reason=needs_unmet")
                publish(.failed(IslandFailure(job: jobs[index], reason: reason)))
                return
            }
            // The work card stays: it is the only sign the question was asked.
            jobs[index].state = .complete(spoken: outcome.spoken)
            emit("authoring finish id=\(stream.islandID) failed=false amended=false")
            if stream.skillIslandUpdate {
                emit("authoring amend not shown id=\(stream.islandID) reason=skill island update")
            } else if !stream.staysOutOfView {
                emit("authoring amend shown id=\(stream.islandID) changed=none")
                coordinator.show(Self.amendReveal(stream, amend: amend, changed: nil,
                                                  inView: coordinator.islandInViewID),
                                 takeCamera: stream.takesCamera)
            }
            publish(.landed(IslandLanding(job: jobs[index], outcome: outcome)))
            return
        }

        // The subject moved while streaming: the answer goes beside it rather than overwrite what arrived. A move that only added follow-ups lands in place.
        var keptFollowUps: [String] = []
        let current = coordinator.document[stream.islandID]?.island?.document
        if current?.revision != amend.previousRevision {
            if let current,
               AuthoringFollowUps.stripping(current.text) == AuthoringFollowUps.stripping(amend.previousText) {
                keptFollowUps = AuthoringFollowUps.questions(in: current.text)
                emit("authoring amend rebased on follow-ups id=\(stream.islandID)"
                     + " from_rev=\(amend.previousRevision) to_rev=\(current.revision) kept=\(keptFollowUps.count)")
            } else {
                landBeside(amend, jobID: jobID, index: index, stream: stream,
                           coordinator: coordinator, outcome: outcome)
                return
            }
        }

        var text = keptFollowUps.isEmpty
            ? amended
            : AuthoringFollowUps.appending(keptFollowUps, to: AuthoringFollowUps.stripping(amended))
        // A pack island is sized to its source after each amend; the sections the amend added are never trimmed.
        let sized = IslandProportion.apply(text, islandID: stream.islandID, boardID: jobs[index].boardID,
                                           protected: IslandProportion.newSections(in: text, since: amend.previousText))
        if let line = sized.line { emit(line + " id=\(stream.islandID)") }
        text = sized.text
        let at = clock()
        coordinator.updateDocument(
            islandID: stream.islandID, journal: true, title: Self.cardHeaderTitle(in: text)
        ) {
            $0.text = text
            $0.status = .complete
            $0.spoken = outcome.spoken
            // `revision + 1` is the revision this write produces, matching the journal row.
            $0.amendments.append(IslandDocument.Amendment(
                jobID: jobID.uuidString, question: amend.question,
                anchorBlockID: amend.anchorBlockID, revision: $0.revision + 1,
                at: at, closedByAgent: amend.complete,
                addedSections: IslandProportion.newSections(in: text, since: amend.previousText).sorted()
            ))
        }
        if amend.complete {
            emit("authoring amend closed subject=\(stream.islandID)")
        }
        // The changed blocks follow the landing, so an unspoken amendment is still shown.
        let patches = Self.patches(previous: amend.previousText, landed: text, islandID: stream.islandID,
                                   base: amend.previousRevision, model: stream.model)
        jobs[index].patches = patches
        coordinator.islandAmended(stream.islandID, changed: patches.compactMap(\.address.part))
        if patches.first == nil {
            // No block changed: this is the only thing that brings the island into view.
            emit("authoring amend shown id=\(stream.islandID) changed=none")
        }
        if stream.staysOutOfView {
            emit("authoring amend not shown id=\(stream.islandID) reason=background section rewrite")
        } else if stream.skillIslandUpdate {
            emit("authoring amend not shown id=\(stream.islandID) reason=skill island update")
        } else {
            coordinator.show(Self.amendReveal(stream, amend: amend, changed: patches.first?.address,
                                              inView: coordinator.islandInViewID),
                             takeCamera: stream.takesCamera)
        }
        foldAwayTheWork(amend, landedOn: stream.islandID, coordinator: coordinator)
        jobs[index].state = .complete(spoken: outcome.spoken)
        voiceTurnLanded(index, on: coordinator)
        emit("authoring finish id=\(stream.islandID) failed=false bytes=\(text.utf8.count)"
             + " changed=\(patches.compactMap(\.address.part).joined(separator: ","))")
        noteLanded(jobs[index], stream: stream, outcome: outcome)
        publish(.landed(IslandLanding(job: jobs[index], outcome: outcome)))
    }

    /// A voice-turn amendment of another island goes to the named block, else the first changed block, else the island.
    private static func amendReveal(_ stream: Stream, amend: Stream.Amend, changed: Address?,
                                    inView: String?) -> Address {
        if stream.takesCamera, inView != stream.islandID, let block = amend.anchorBlockID {
            return Address(surface: stream.islandID, part: block)
        }
        return changed ?? Address(surface: stream.islandID)
    }

    /// One patch per added or rewritten block, from comparing statements rather than the model's own report. The answer leads.
    nonisolated static func patches(
        previous: String, landed: String, islandID: String, base: Int, model: String
    ) -> [Patch] {
        let previousText = strippingSpokenFooter(previous)
        var ids = OpenUILang.changedStatementIDs(from: previousText, to: landed)
        let known = Set(OpenUILang.statementIDs(in: previousText))
        let row = rootChildIDs(landed.components(separatedBy: "\n").first(where: { isCompleteRootCard($0) }) ?? "")
        if let answer = row.first(where: { !known.contains($0) && ids.contains($0) }),
           let at = ids.firstIndex(of: answer) {
            ids.insert(ids.remove(at: at), at: 0)
        }
        return ids.map {
            Patch(address: Address(surface: islandID, part: $0), by: .agent(model), base: base)
        }
    }

    /// An amendment reply has no root; on its own island its sections go into a fresh card under `title`.
    nonisolated static func standalone(amendment reply: String, title: String) -> String {
        let base = "root = Card([header])\nheader = CardHeader(\(OpenUILang.string(title)))"
        guard case let .applied(text, _, _, _) = IslandAmendOps.applying(reply, to: base, insertsAtEnd: true)
        else { return reply }
        return text
    }

    /// Repairs, on open, cards saved as a bare amendment before `standalone` existed.
    public static func repairBareAmendments(on surface: any IslandSurface) {
        for object in surface.document.objects.values {
            guard let text = object.island?.document?.text,
                  !text.components(separatedBy: "\n").contains(where: { OpenUILang.statementID(of: $0) == "root" }),
                  IslandAmendOps.ops(in: text) != nil else { continue }
            let repaired = standalone(amendment: text, title: object.label ?? "")
            guard repaired != text else { continue }
            surface.updateDocument(islandID: object.id, journal: true, title: nil) { $0.text = repaired }
            Trace.line("island repaired bare amendment id=\(object.id)")
        }
    }

    /// An amendment whose subject changed or vanished lands as its own island (with an arrow when the subject is still there) and is still recorded as an amendment there.
    private func landBeside(
        _ amend: Stream.Amend, jobID: UUID, index: Int, stream: Stream,
        coordinator: any IslandSurface, outcome: AuthoringRunner.Outcome
    ) {
        emit(
            "authoring amend superseded subject=\(stream.islandID)"
                + " run=\(amend.context?.runID.uuidString.lowercased() ?? "none")"
        )

        let islandID = Self.islandID(for: jobID)
        let title = jobs[index].title
        let parent = coordinator.document[stream.islandID]?.island == nil ? nil : stream.islandID
        coordinator.mintIsland(
            id: islandID, type: "openui", title: title,
            document: IslandDocument(
                source: .authored(jobID: jobID, model: stream.model),
                parentIslandID: parent,
                anchor: parent.map { IslandDocument.Anchor(islandID: $0, block: amend.anchorBlockID) }
            ),
            parentIslandID: parent,
            size: nil,
            cause: "amend_superseded"
        )
        if let parent {
            coordinator.addConversationEdge(from: parent, to: islandID, label: title)
        }

        let text = Self.standalone(amendment: outcome.text, title: title)
        let at = clock()
        coordinator.updateDocument(
            islandID: islandID, journal: true, title: Self.cardHeaderTitle(in: text)
        ) {
            $0.text = text
            $0.status = .complete
            $0.spoken = outcome.spoken
            // Recorded where it landed: `AnswerAnnouncement.closedByAgent` looks the job up in `amendments`.
            $0.amendments.append(IslandDocument.Amendment(
                jobID: jobID.uuidString, question: amend.question,
                anchorBlockID: amend.anchorBlockID, revision: $0.revision + 1,
                at: at, closedByAgent: amend.complete
            ))
        }
        if amend.complete {
            emit("authoring amend closed subject=\(islandID)")
        }
        foldAwayTheWork(amend, landedOn: islandID, coordinator: coordinator)
        // Readers of a finished job must find the answer on this island.
        jobs[index].islandID = islandID
        jobs[index].parentIslandID = parent
        jobs[index].state = .complete(spoken: outcome.spoken)
        voiceTurnLanded(index, on: coordinator)
        emit("authoring finish id=\(islandID) failed=false bytes=\(text.utf8.count)")
        publish(.landed(IslandLanding(job: jobs[index], outcome: outcome)))
    }

    /// A progress card lives only while its work runs. Called only from a landing; a failed amendment keeps its card as evidence.
    private func foldAwayTheWork(_ amend: Stream.Amend, landedOn island: String,
                                 coordinator: any IslandSurface) {
        guard let card = amend.context?.workingIslandID else { return }
        guard card != island, coordinator.document[card] != nil else {
            emit("working card close skipped card=\(card) landed_on=\(island) reason=no card on the board")
            return
        }
        guard case let .applied(revision) = coordinator.removeIsland(islandID: card), revision >= 0 else {
            emit("working card close skipped card=\(card) landed_on=\(island) reason=card not removable")
            return
        }
        emit("working card closed card=\(card) landed_on=\(island) by=amend")
    }

    /// What an amendment lands; `nil` when the model added nothing. The targeted `AMEND:` reply is applied first; the whole-document path (take, move the answer, or graft onto the previous text) runs only when it cannot be.
    nonisolated static func amended(
        previous: String, model: String, anchorBlockID: String?, sectionAtEnd: Bool = false,
        question: String? = nil, islandID: String = "-", promptChars: Int = 0, trace: (String) -> Void
    ) -> String? {
        let base = strippingSpokenFooter(previous)
        let placedText: String
        var targeted = false
        switch IslandAmendOps.applying(model, to: base, insertsAtEnd: sectionAtEnd,
                                       fallbackAfter: sectionAtEnd ? nil : anchorBlockID) {
        case let .applied(text, sections, kinds, skipped):
            trace("island amend targeted island=\(islandID) sections=\(names(sections))"
                  + " ops=\(kinds.joined(separator: "|")) prompt_chars=\(promptChars)"
                  + " reply_chars=\(model.count) skipped=\(names(skipped))")
            placedText = text
            targeted = true
        case let .notApplied(reason):
            trace("island amend fallback reason=\(reason) island=\(islandID) prompt_chars=\(promptChars)")
            let statements = model.components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix(IslandAmendOps.marker) }
                .joined(separator: "\n")
            guard let text = placed(previous: previous, model: statements,
                                    anchorBlockID: sectionAtEnd ? nil : anchorBlockID, trace: trace)
            else { return nil }
            placedText = text
        }
        let landed = keepingFigures(previous: base, landed: placedText,
                                    question: question, anchorBlockID: anchorBlockID, trace: trace)
        // Only what this amendment added; an earlier unnamed statement is not this answer's.
        let added = Set(OpenUILang.statementIDs(in: landed))
            .subtracting(OpenUILang.statementIDs(in: previous))
        // A targeted reply already placed inserted sections; a replaced section keeps its place.
        let section = sectionAtEnd && !targeted ? Self.movingToEnd(landed, ids: added) : landed
        return showingUnreachable(section, among: added)
    }

    /// An amendment carries these forward unless the request names them.
    nonisolated static let figureComponents: Set<String> = ["Flow", "Sequence", "Loop", "Variants", "World"]

    nonisolated private static func figureWords(_ component: String) -> [String] {
        let shared = [" diagram ", " figure "]
        switch component {
        case "Flow": return shared + [" flow ", " flowchart "]
        case "Sequence": return shared + [" sequence ", " timeline "]
        case "Loop": return shared + [" loop ", " frames ", " animation "]
        case "Variants": return shared + [" variants ", " variant "]
        case "World": return shared + [" world ", " simulation "]
        default: return shared
        }
    }

    nonisolated static func component(of line: String) -> String? {
        guard let equals = line.firstIndex(of: "=") else { return nil }
        let expression = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        guard let open = expression.firstIndex(of: "(") else { return nil }
        let name = expression[..<open].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return nil }
        return name
    }

    /// Puts back every figure of the previous document the model removed, retyped, or unlinked, unless the request names it or was asked of it.
    nonisolated static func keepingFigures(
        previous: String, landed: String, question: String?, anchorBlockID: String?,
        trace: (String) -> Void
    ) -> String {
        func lineMap(_ document: String) -> [String: String] {
            var byID: [String: String] = [:]
            for raw in document.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = String(raw)
                if let id = OpenUILang.statementID(of: line), byID[id] == nil {
                    byID[id] = line.trimmingCharacters(in: .whitespaces)
                }
            }
            return byID
        }
        let before = lineMap(previous)
        let figures = OpenUILang.statementIDs(in: previous).filter { id in
            before[id].flatMap(component(of:)).map(figureComponents.contains) ?? false
        }
        guard !figures.isEmpty else { return landed }

        func held(_ id: String) -> [String] {
            var order: [String] = []
            var seen: Set<String> = []
            func walk(_ id: String) {
                guard seen.insert(id).inserted, let line = before[id] else { return }
                order.append(id)
                for child in OpenUILang.referencedIDs(in: line).sorted() { walk(child) }
            }
            walk(id)
            return order
        }
        let words = " " + (question ?? "").lowercased().split { !$0.isLetter }.joined(separator: " ") + " "
        func reaches(_ document: String, _ id: String) -> Bool {
            let lines = lineMap(document)
            var seen: Set<String> = []
            var queue = ["root"]
            while let next = queue.popLast() {
                guard seen.insert(next).inserted, let line = lines[next] else { continue }
                if next == id { return true }
                queue.append(contentsOf: OpenUILang.referencedIDs(in: line))
            }
            return false
        }

        var text = landed
        var kept: [String] = []
        var restored: [String] = []
        var named: [String] = []
        for figure in figures {
            let kind = before[figure].flatMap(component(of:)) ?? ""
            let holds = held(figure)
            if figureWords(kind).contains(where: words.contains)
                || anchorBlockID.map(holds.contains) == true {
                named.append(figure)
                continue
            }
            let after = lineMap(text)
            var lines = text.components(separatedBy: "\n")
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
            var changed = false
            // The figure's own line when removed or retyped; the lines it holds only when gone.
            if let line = after[figure], component(of: line) != kind, let old = before[figure],
               let at = lines.firstIndex(where: { OpenUILang.statementID(of: $0) == figure }) {
                lines[at] = old
                changed = true
            }
            for id in holds where after[id] == nil {
                if let old = before[id] { lines.append(old); changed = true }
            }
            // Back in the row after the nearest earlier block still there.
            let candidate = lines.joined(separator: "\n")
            if !reaches(candidate, figure),
               let root = lines.firstIndex(where: { isCompleteRootCard($0) }) {
                let previousRow = rootChildIDs(previous.components(separatedBy: "\n")
                    .first(where: { isCompleteRootCard($0) }) ?? "")
                let top = previousRow.first { held($0).contains(figure) } ?? figure
                let entry = reaches(candidate, top) || lineMap(candidate)[top] == nil ? figure : top
                lines[root] = rewritingRootList(lines[root]) { row in
                    var row = row.filter { $0 != entry }
                    var at = row.startIndex
                    if let index = previousRow.firstIndex(of: top) {
                        for earlier in previousRow[..<index].reversed() {
                            if let found = row.firstIndex(of: earlier) { at = row.index(after: found); break }
                        }
                    }
                    row.insert(entry, at: at)
                    return row
                }
                changed = true
            }
            if changed {
                text = lines.joined(separator: "\n")
                restored.append(figure)
            } else {
                kept.append(figure)
            }
        }
        trace("[canvas island-plan] amend keeps figures=\(names(kept + restored))"
              + " restored=\(names(restored)) named=\(names(named))")
        return text
    }

    /// Keeps the question heading, divider and answer adjacent at the end of the row.
    nonisolated private static func movingToEnd(_ document: String, ids: Set<String>) -> String {
        var lines = document.components(separatedBy: "\n")
        guard let root = lines.firstIndex(where: { isCompleteRootCard($0) }) else { return document }
        lines[root] = rewritingRootList(lines[root]) { row in
            row.filter { !ids.contains($0) } + row.filter { ids.contains($0) }
        }
        return lines.joined(separator: "\n")
    }

    /// Names every unreachable top-level statement in the root's row, before a trailing `asked` or `followUps`. `among` limits it.
    nonisolated static func showingUnreachable(_ document: String, among: Set<String>? = nil) -> String {
        let unshown = errors(in: document).unshown.filter { among?.contains($0) ?? true }
        guard !unshown.isEmpty else { return document }
        var lines = document.components(separatedBy: "\n")
        guard let root = lines.firstIndex(where: { isCompleteRootCard($0) }) else { return document }
        var namedElsewhere = Set<String>()
        for line in lines {
            guard let id = OpenUILang.statementID(of: line) else { continue }
            namedElsewhere.formUnion(OpenUILang.referencedIDs(in: line).subtracting([id]))
        }
        let orphans = unshown.filter { !namedElsewhere.contains($0) }
        guard !orphans.isEmpty else { return document }
        lines[root] = rewritingRootList(lines[root]) { inserting(orphans, beforeFollowUpsIn: $0) }
        return lines.joined(separator: "\n")
    }

    nonisolated private static let followUpIDs: Set<String> = ["asked", "followUps"]

    /// Inserts `ids` into a root row before its trailing `asked` and `followUps`, which always come last.
    nonisolated static func inserting(_ ids: [String], beforeFollowUpsIn row: [String]) -> [String] {
        var row = row
        var at = row.endIndex
        while at > row.startIndex, followUpIDs.contains(row[row.index(before: at)]) {
            at = row.index(before: at)
        }
        row.insert(contentsOf: ids, at: at)
        return row
    }

    nonisolated private static func placed(
        previous: String, model: String, anchorBlockID: String?, trace: (String) -> Void
    ) -> String? {
        // Strips the old footer from both sides so it is neither a duplicate nor a lost statement.
        let previousText = strippingSpokenFooter(previous)
        let modelText = strippingSpokenFooter(model)

        let previousIDs = OpenUILang.statementIDs(in: previousText)
        let modelIDs = OpenUILang.statementIDs(in: modelText)
        let known = Set(previousIDs)
        let present = Set(modelIDs)
        var seen = Set<String>()
        let added = modelIDs.filter { !known.contains($0) && seen.insert($0).inserted }
        let dropped = previousIDs.filter { !present.contains($0) }

        let referenced = OpenUILang.referencedIDs(in: modelText)
        func traceDropReasons() {
            guard !dropped.isEmpty else { return }
            let reasons = dropped.map { id in
                "\(id):\(referenced.contains(id) ? "named-not-defined" : "not-mentioned")"
            }
            trace("authoring amend drop reasons model_statements=\(modelIDs.count) "
                  + "model_root=\(modelIDs.first == "root") added=\(added.count) "
                  + "model_bytes=\(modelText.utf8.count) \(reasons.joined(separator: ","))")
        }

        guard !added.isEmpty else {
            trace("authoring amend repaired dropped=\(names(dropped)) kept=0")
            traceDropReasons()
            trace("authoring amend no-answer reason=\(modelIDs.isEmpty ? "model wrote no statements" : "every model statement already existed")")
            return nil
        }

        // The answer is the first new id in the root's row, the order a reader sees; `added[0]` only when none is named there.
        let namedInRoot = rootChildIDs(modelText.components(separatedBy: "\n")
            .first(where: { isCompleteRootCard($0) }) ?? "")
        let isNew = Set(added)
        let answerID = namedInRoot.first(where: { isNew.contains($0) }) ?? added[0]

        let redefined = modelIDs.count != present.count
        guard dropped.isEmpty, !redefined, modelIDs.first == "root" else {
            trace("authoring amend repaired dropped=\(names(dropped)) kept=\(added.count)")
            traceDropReasons()
            if dropped.isEmpty {
                trace("authoring amend repair reason=\(redefined ? "an identifier defined twice" : "first statement is not root")")
            }
            return repaired(previous: previousText, model: modelText,
                            added: added, answerID: answerID, anchorBlockID: anchorBlockID)
        }
        return moved(modelText, answerID: answerID, after: anchorBlockID, trace: trace)
    }

    /// Previous document plus the model's new statements, the first named after the anchor (or last). The model's root line is discarded.
    nonisolated private static func repaired(
        previous: String, model: String, added: [String], answerID: String, anchorBlockID: String?
    ) -> String {
        var lines = previous.components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }

        // `remove`, so an id defined twice is appended once.
        var wanted = Set(added)
        for line in model.components(separatedBy: "\n") {
            guard let id = OpenUILang.statementID(of: line), wanted.remove(id) != nil else { continue }
            lines.append(line.trimmingCharacters(in: .whitespaces))
        }

        guard let root = lines.firstIndex(where: { isCompleteRootCard($0) }) else {
            return lines.joined(separator: "\n")
        }
        lines[root] = rewritingRootList(lines[root]) { ids in
            var ids = ids
            if let anchorBlockID, let at = ids.firstIndex(of: anchorBlockID) {
                ids.insert(answerID, at: ids.index(after: at))
            } else {
                ids.append(answerID)
            }
            return ids
        }
        return lines.joined(separator: "\n")
    }

    /// Puts the answer right after the anchored block. An answer nothing names goes into the row so it is never invisible; a nested one stays.
    nonisolated private static func moved(
        _ document: String, answerID: String, after anchorBlockID: String?, trace: (String) -> Void
    ) -> String {
        var lines = document.components(separatedBy: "\n")
        guard let root = lines.firstIndex(where: { isCompleteRootCard($0) }) else { return document }
        let ids = rootChildIDs(lines[root])

        guard ids.contains(answerID) else {
            guard !OpenUILang.referencedIDs(in: document).contains(answerID) else { return document }
            var placed = ids
            let anchorAt = anchorBlockID.flatMap { placed.firstIndex(of: $0) }
            if let anchorAt {
                placed.insert(answerID, at: placed.index(after: anchorAt))
            } else {
                placed.append(answerID)
            }
            lines[root] = rewritingRootList(lines[root]) { _ in placed }
            trace("authoring amend moved id=\(answerID) after=\(anchorAt == nil ? "end" : anchorBlockID!)")
            return lines.joined(separator: "\n")
        }

        guard let anchorBlockID, let at = ids.firstIndex(of: anchorBlockID) else { return document }
        let after = ids.index(after: at)
        if after < ids.count, ids[after] == answerID { return document }

        var reordered = ids.filter { $0 != answerID }
        guard let anchorAt = reordered.firstIndex(of: anchorBlockID) else { return document }
        reordered.insert(answerID, at: reordered.index(after: anchorAt))
        lines[root] = rewritingRootList(lines[root]) { _ in reordered }
        trace("authoring amend moved id=\(answerID) after=\(anchorBlockID)")
        return lines.joined(separator: "\n")
    }

    nonisolated private static func strippingSpokenFooter(_ document: String) -> String {
        var lines = document.components(separatedBy: "\n")
        guard lines.contains(where: { OpenUILang.statementID(of: $0) == spokenFooterID }) else {
            return document
        }
        lines.removeAll { OpenUILang.statementID(of: $0) == spokenFooterID }
        if let root = lines.firstIndex(where: { isCompleteRootCard($0) }) {
            lines[root] = rewritingRootList(lines[root]) { $0.filter { $0 != spokenFooterID } }
        }
        return lines.joined(separator: "\n")
    }

    nonisolated private static func rootChildIDs(_ line: String) -> [String] {
        guard let open = line.firstIndex(of: "["), let close = line.lastIndex(of: "]"), open < close else {
            return []
        }
        return line[line.index(after: open)..<close]
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Only for a line `isCompleteRootCard` passed, whose list is bare identifiers.
    nonisolated private static func rewritingRootList(
        _ line: String, _ transform: ([String]) -> [String]
    ) -> String {
        guard let open = line.firstIndex(of: "["), let close = line.lastIndex(of: "]"), open < close else {
            return line
        }
        return String(line[...open]) + transform(rootChildIDs(line)).joined(separator: ", ")
            + String(line[close...])
    }

    /// `none` so `dropped=` is never empty in the log.
    nonisolated private static func names(_ ids: [String]) -> String {
        ids.isEmpty ? "none" : ids.joined(separator: ",")
    }

    /// Same Status callout shape and title the working island uses when authoring is off.
    private static func failureDocument(_ reason: String) -> String {
        [
            OpenUILang.statement("root", "Card(\(OpenUILang.list(["outcome"])))"),
            OpenUILang.statement(
                "outcome",
                "Callout(\(OpenUILang.string("error")), \(OpenUILang.string("Status")), \(OpenUILang.string(reason)))"
            ),
        ].joined(separator: "\n")
    }

    /// `nil` for no header or an empty title, leaving the island's name alone. Uses `FollowUpRouter`'s line scanner so the two readers do not drift.
    static func cardHeaderTitle(in document: String) -> String? {
        for raw in document.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard FollowUpRouter.callName(of: line) == "CardHeader" else { continue }
            let title = FollowUpRouter.stringLiterals(in: line).first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return title.isEmpty ? nil : title
        }
        return nil
    }

    /// The provider's own words wherever there are any.
    private static func describe(_ failure: AuthoringRunner.Failure) -> String {
        switch failure {
        case let .http(status, body): return "http \(status): \(body.prefix(200))"
        case let .transport(message): return "transport: \(message)"
        case let .refused(provider, message): return "refused by \(provider): \(message)"
        // The diagnosis is what makes the island actionable.
        case let .empty(diagnosis): return "the model returned nothing (\(diagnosis))"
        case let .invalidDocument(reason): return "the document could not be rendered (\(reason))"
        case .cancelled: return "cancelled"
        }
    }

    /// Trace only: writes the raw output to `/tmp/canvas-author/`. Nothing reads it back.
    private func saveRawOutput(_ raw: String, islandID: String, amend: Bool) {
        #if os(WASI)
        return  // No /tmp to read it back from on the web.
        #else
        guard Trace.isEnabled else { return }
        let folder = URL(fileURLWithPath: "/tmp/canvas-author", isDirectory: true)
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let safeID = islandID.replacingOccurrences(of: "/", with: "_")
        let url = folder.appendingPathComponent("\(safeID)-\(stamp).txt")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(raw.utf8).write(to: url)
            emit("author raw saved id=\(islandID) kind=\(amend ? "amend" : "new") "
                 + "path=\(url.path) bytes=\(raw.utf8.count)")
        } catch {
            emit("author raw save failed id=\(islandID) \(error.localizedDescription)")
        }
        #endif
    }

    private func emit(_ message: String) {
        if let trace {
            trace(message)
        } else {
            Trace.line(message)
        }
    }
}

// MARK: - Island outcomes

extension AuthoringCoordinator: IslandOutcomes {
    public func addObserver(_ observer: any IslandOutcomeObserver) {
        outcomeObservers.append(WeakIslandOutcomeObserver(observer))
    }

    /// Drops dead observers first.
    private func publish(_ outcome: IslandOutcome) {
        outcomeObservers.removeAll { $0.observer == nil }
        for entry in outcomeObservers {
            entry.observer?.islandOutcome(outcome)
        }
    }
}
