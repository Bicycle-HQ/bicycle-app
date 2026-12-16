import Base
import Compose
import KnowledgeBase
import Stage
import Work
import Foundation
import JournalKit
import SwiftUI

// Deliberately thin: every decision lives in `BoardCanvasCoordinator`; this view builds the hierarchy and forwards closures.

struct BoardCanvasScreen: View, Equatable {
    let board: Board

    /// What the `nativeIslands` builders read; the builders are closures and cannot be compared.
    struct IslandInputs: Equatable {
        var session: AgentSession?
        var hasCoordinator = false
        var previewStartFailures: [String: String] = [:]
    }

    let islandInputs: IslandInputs

    let nativeIslands: NativeIslandRegistry

    var onClearBoard: (() -> Void)?

    var onCoordinator: (BoardCanvasCoordinator) -> Void = { _ in }

    @Environment(AppModel.self) private var model

    /// Kept for the view's lifetime: the coordinator replays the journal at open, so rebuilding per body would replay per render.
    @State private var coordinator: BoardCanvasCoordinator?

    /// Created before the coordinator: every host model takes its `sendToPage` closure at init, before any WKWebView exists.
    @State private var bridges = BridgeTable()
    @State private var aboutLines = IslandAbout.Memo()

    /// The islands navigator starts closed each time a board opens, whatever
    /// an earlier visit left; the map button opens it for this visit.
    @State private var navigatorCollapsed = true

    init(board: Board, nativeIslands: NativeIslandRegistry = .placeholders,
         islandInputs: IslandInputs = IslandInputs(),
         onClearBoard: (() -> Void)? = nil,
         onCoordinator: @escaping (BoardCanvasCoordinator) -> Void = { _ in }) {
        self.board = board
        self.nativeIslands = nativeIslands
        self.islandInputs = islandInputs
        self.onClearBoard = onClearBoard
        self.onCoordinator = onCoordinator
    }

    /// Closures are left out of the comparison; they write the owner's state, which stays the same objects across passes.
    nonisolated static func == (lhs: BoardCanvasScreen, rhs: BoardCanvasScreen) -> Bool {
        MainActor.assumeIsolated {
            lhs.board == rhs.board && lhs.islandInputs == rhs.islandInputs
        }
    }

    var body: some View { content }

    @ViewBuilder
    private var content: some View {
        if let coordinator {
            BaseCanvasView(model: coordinator.canvas,
                           onPaste: { model.paste(boardID: board.id) },
                           onDictatedText: model.wisprMode.isEnabled
                               ? { model.takeDictatedTurn($0, from: "Wispr Flow", boardID: board.id) } : nil,
                           onClearBoard: onClearBoard,
                           onDuplicateBoard: { model.duplicateBoard(board) },
                           onBoardTap: { hitID in coordinator.boardTapped(on: hitID) },
                           onDropImage: { model.dropImage(at: $0, boardID: board.id) },
                           laser: coordinator.laser) { object in
                islandContent(object, coordinator: coordinator)
            }
            .frame(minHeight: 420)
            .background(CanvasScreenAnchor(boardID: board.id, router: model.cameraRouter))
            .overlay(alignment: .bottomTrailing) {
                if coordinator.canvas.presentedIslandID == nil {
                    NavigatorView(model: coordinator.canvas, isCollapsed: $navigatorCollapsed)
                        .padding(Space.lg)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if coordinator.canvas.presentedIslandID == nil {
                    BroadFolderNotice(board: board)
                }
            }
            .overlay(alignment: .top) { ClaudeSignInBar() }
            .overlay(alignment: .top) {
                if model.voice.heldElsewhere.contains(board.id) {
                    HStack(spacing: 10) {
                        Text("Open on another device")
                        Button("Take back") { model.voice.takeBackBoard(board.id) }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 12)
                }
            }
            // Covers a mid-session toggle; `onAppear` cannot, because the flag can flip on a board already open.
            .onChange(of: isDebugOn) { _, on in coordinator.setDebugIslandVisible(on) }
            .onChange(of: model.voice.conversation.status) { _, _ in
                coordinator.refreshEditableVoiceStrips()
            }
            .onDisappear {
                // After Clear Board the new screen's coordinator may already be registered: drop only this screen's own.
                let registered = model.canvasRegistry.coordinator(for: board.id)
                guard registered == nil || registered === coordinator else { return }
                Trace.line("island page: screen for board=\(String(board.id.uuidString.prefix(8))) unregistered")
                model.canvasRegistry.unregister(board.id)
            }
        } else {
            Color.clear
                .frame(height: Space.xxxl)
                .onAppear {
                    let coordinator = makeCoordinator()
                    coordinator.setDebugIslandVisible(isDebugOn)
                    self.coordinator = coordinator
                    onCoordinator(coordinator)
                }
        }
    }

    /// The same test that shows `VoicePanel`'s debug panel, scoped to this session so one session's trace never un-minimizes another board's island.
    private var isDebugOn: Bool {
        // Dev mode first: a debug build turns debug mode on at launch, and a new user must never see this island.
        guard DevMode.shared.isOn else { return false }
        guard let session = model.session(for: board) else { return false }
        let voice = model.voice
        let isThisSession = voice.conversationSessionID == nil || voice.conversationSessionID == session.id
        return DebugModeFlag.shared.isOn || (isThisSession && voice.voiceDebug != nil)
    }

    // MARK: - Island content

    /// A retired type draws nothing, not even chrome, so it is checked before `IslandChromeView` is built. The chrome gets a local viewport because `BaseCanvasView` has already positioned this slot; the real one would apply the transform twice.
    @ViewBuilder
    private func islandContent(_ object: CanvasObject, coordinator: BoardCanvasCoordinator) -> some View {
        let zoom = coordinator.canvas.viewport.zoom
        let focused = coordinator.canvas.keepsLive(object.id)
        // No payload is legacy data; matches the decoder's own "excalidraw" default.
        let entry = NativeIslandCatalog.entry(
            for: object.island?.islandType ?? NativeIslandCatalog.excalidraw.type
        )

        // A replay board's cards present no run.
        let run = ChatReplayBoards.shared.isReplayBoard(board.id) ? nil
            : model.presentedRun(islandID: object.id, boardID: board.id)
        if entry.retired {
            EmptyView()
        } else {
            IslandChromeView(
                object: object,
                viewport: CanvasViewport(offset: object.frame.origin, zoom: zoom),
                controller: coordinator.frameController,
                // A default island would be minted straight back by `mintMissingDefaults`, so it gets no remove button.
                canRemove: coordinator.canRemoveIsland(object.id),
                onRemove: {
                    coordinator.removeIsland(islandID: object.id)
                    bridges.remove(islandID: object.id)
                },
                onShowRun: run.flatMap { run -> (() -> Void)? in
                    WorkingIslandDriver.islandID(for: run) == object.id ? nil : { model.showRun(run) }
                },
                onShowBrief: run.map { run in { model.revealBrief(for: run, boardID: board.id) } },
                isPresented: coordinator.canvas.presentedIslandID == object.id,
                onTogglePresentation: { coordinator.toggleIslandPresentation(object.id) },
                onTitleBarHeight: { [weak coordinator] points in
                    coordinator?.noteIslandTitleBarHeight(object.id, points: points)
                }
            ) {
                switch entry.surface {
                case .web:
                    webIslandContent(object, entry: entry, coordinator: coordinator, zoom: zoom, focused: focused)
                case .native:
                    if entry.type == NativeIslandCatalog.image.type {
                        ImageIslandView(object: object)
                    } else {
                        NativeIslandDetail(
                            label: object.label ?? entry.title,
                            about: aboutLine(object, entry: entry),
                            zoom: zoom,
                            canvasSize: object.frame.size.cgSize,
                            focused: focused
                        ) {
                            if entry.type == NativeIslandCatalog.pastedText.type {
                                PastedTextIslandView(object: object)
                            } else if entry.type == NativeIslandCatalog.github.type {
                                GitHubIslandView(object: object, onWalk: walkPullRequest(object)) {
                                    model.refreshGitHubCard(islandID: object.id, boardID: board.id)
                                }
                            } else {
                                nativeIslands.content(for: object, entry: entry)
                            }
                        }
                    }
                }
            }
        }
    }

    private func walkPullRequest(_ object: CanvasObject) -> (() -> Void)? {
        guard let url = object.island?.github?.url,
              PullRequestRef.first(in: url.absoluteString) != nil else { return nil }
        let boardID = board.id, islandID = object.id
        return { [model] in model.walkPullRequest(boardID: boardID, islandID: islandID) }
    }

    private func aboutLine(_ object: CanvasObject, entry: NativeIslandCatalog.Entry) -> String {
        let brief = model.presentedRun(islandID: object.id, boardID: board.id)?.brief
        return aboutLines.line(
            for: object, kind: entry.title, brief: brief,
            pageTitle: IslandPageTitles.shared.title(for: object.id)
        )
    }

    /// The host stays in the tree at every zoom for every web island: swapping it for a snapshot view tears the web view down before `goCold` can take the snapshot.
    @ViewBuilder
    private func webIslandContent(
        _ object: CanvasObject,
        entry: NativeIslandCatalog.Entry,
        coordinator: BoardCanvasCoordinator,
        zoom: CGFloat,
        focused: Bool
    ) -> some View {
        if let descriptor = entry.web {
            // The coordinator's own model, the one `pushScene` queues into, so the same object that buffered the scene hears `ready`.
            IslandWebHost(
                zoom: zoom,
                focused: focused,
                host: coordinator.host(for: object.id),
                bridge: bridges.bridge(for: object.id),
                label: object.label ?? entry.title,
                about: aboutLine(object, entry: entry),
                islandID: object.id,
                descriptor: descriptor,
                webURL: descriptor.source == .externalURL ? object.island?.webURL : nil,
                onURLChange: descriptor.source == .externalURL
                    ? { [weak coordinator] url in coordinator?.noteWebViewURL(islandID: object.id, url: url) }
                    : nil,
                replayBoard: ChatReplayBoards.shared.isReplayBoard(coordinator.boardID)
            )
            .overlay(alignment: .topTrailing) {
                if model.sketchWalkWaiting[board.id] == object.id {
                    let boardID = board.id, islandID = object.id
                    Button { model.walkSketchMap(boardID: boardID, islandID: islandID) } label: {
                        Label("Walk me through this", systemImage: "figure.walk")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(8)
                }
            }
        }
    }

    // MARK: - Wiring

    private func makeCoordinator() -> BoardCanvasCoordinator {
        let journal = model.journal
        let events = journal.flatMap { try? $0.events(boardID: board.id) } ?? []
        let coordinator = BoardCanvasCoordinator(
            boardID: board.id,
            sessionID: board.sessionID,
            events: events,
            appendEvent: { event in _ = try? journal?.append(event) },
            narrationSink: { [model] sentence in
                Trace.line("canvas narration: \(sentence)")
                model.canvasRegistry.appendNarration(sentence, for: board.id)
            },
            sendToPage: { [bridges] islandID, message in
                // With no host mounted the bridge answers nothing and the host model queues; the next page's `ready` flush replays it.
                bridges.bridge(for: islandID).send(message)
            },
            laserCapturer: WindowCapture(noPermission: { [model] in
                model.manager.notifications.ask(
                    sessionLabel: "Laser",
                    detail: "The laser needs Screen Recording permission. Turn it on in System Settings › Privacy & Security › Screen Recording, then reopen Bicycle.",
                    actions: [.openSettings]) { action in
                        guard action == .openSettings else { return }
                        MainActor.assumeIsolated { MacPermissions.openScreenRecordingSettings() }
                    }
            })
        )
        coordinator.workingMemory = model.workingMemoryCacheWriter
        // Wired here because this screen is the one caller that knows both the document and the catalog. Unknown ids fall back to the excalidraw minimum.
        coordinator.frameController.minSizeProvider = { [weak coordinator] id in
            guard let type = coordinator?.document[id]?.island?.islandType else {
                return NativeIslandCatalog.excalidraw.minSize
            }
            return NativeIslandCatalog.entry(for: type).minSize
        }
        let registry = model.canvasRegistry
        let boardID = board.id
        registry.register(coordinator, for: boardID)
        model.observeBoardEvents(on: boardID)
        Trace.line("island page: screen for board=\(String(boardID.uuidString.prefix(8))) registered")
        // First moment after replay that a card or a held answer can be written into.
        model.outcomeHandler.boardOpened(boardID)
        model.remindOpenWait(boardID: boardID)
        model.agentRunBoardOpened(boardID: boardID)
        model.brainstormBoardOpened(boardID: boardID)
        model.decisionBoardOpened(boardID: boardID)
        AuthoringCoordinator.repairBareAmendments(on: coordinator)
        registry.updateSummary(coordinator.summary.render(), for: boardID)
        registry.updateDrawnPlan(DrawnPlan(document: coordinator.document), for: boardID)
        coordinator.onDocumentChanged = { [weak coordinator] in
            guard let coordinator else { return }
            registry.updateSummary(coordinator.summary.render(), for: boardID)
            registry.updateDrawnPlan(DrawnPlan(document: coordinator.document), for: boardID)
            model.narratedDocumentDidChange(boardID: boardID)
        }
        // No initial push: a board opens with nothing selected.
        coordinator.onSelectionChanged = { [weak coordinator] in
            guard let coordinator else { return }
            registry.updateSelection(
                anchor: coordinator.selectedAnchor, text: coordinator.selectedTextForTurn,
                sketch: coordinator.sketchSelectionForPrompt, for: boardID
            )
        }
        coordinator.laser.onChange = { [weak coordinator] in
            registry.updateLaser(coordinator?.laser.marks, holdsEvents: coordinator?.laser.holdsEvents ?? false,
                                 for: boardID)
        }
        // `FollowUpDriver` traces the same line before deciding; hand-run greps rely on it.
        coordinator.onIslandAction = { [weak model] islandID, action in
            model?.islandAction(boardID: boardID, islandID: islandID, action: action)
        }
        coordinator.onRenderErrors = { [weak model] islandID, errors in
            guard let model else { return }
            Task { @MainActor in
                await model.authoring.fixingRenderErrors(islandID: islandID, errors: errors)
            }
        }
        // Each open task owns a board area; its label shows run, wait or done.
        TaskAreaWiring.wire(coordinator, model: model)
        mintOpenUIDemoIfRequested(on: coordinator)
        return coordinator
    }

    // MARK: - Demo hook

    /// `CANVAS_OPENUI_DEMO=1` smoke test, not a feature. Idempotent: an existing `demo-a` skips the mint.
    private func mintOpenUIDemoIfRequested(on coordinator: BoardCanvasCoordinator) {
        guard ProcessInfo.processInfo.environment["CANVAS_OPENUI_DEMO"] == "1" else { return }
        guard coordinator.document["demo-a"] == nil else { return }

        let demoAText = """
        root = Card([h, lb, bs])
        h = CardHeader("Cold start", "Why did the first reply take so long?")
        lb = ListBlock([li1, li2])
        li1 = ListItem("Model load", "The weights were not resident yet")
        li2 = ListItem("First token", "Warm-up cost paid once per session")
        bs = Buttons([b1])
        b1 = Button("Why?", Action([@ToAssistant("why:s1")]), "primary")
        """
        _ = coordinator.mintIsland(
            id: "demo-a", type: "openui", title: "Demo: cold start",
            document: IslandDocument(
                text: demoAText, revision: 0, status: .complete,
                source: .authored(jobID: UUID(), model: "demo")
            ),
            parentIslandID: nil,
            cause: "demo"
        )

        let demoBText = """
        root = Card([h])
        h = CardHeader("It starts cold", "Every board opens a fresh process.")
        """
        _ = coordinator.mintIsland(
            id: "demo-b", type: "openui", title: "Demo: answer",
            document: IslandDocument(
                text: demoBText, revision: 0, status: .complete,
                source: .authored(jobID: UUID(), model: "demo")
            ),
            parentIslandID: "demo-a",
            cause: "demo"
        )

        _ = coordinator.addConversationEdge(from: "demo-a", to: "demo-b", label: "why does it start cold?")
    }
}

// MARK: - The native-island seam

/// Builders the screen's caller registers for native island types. Anything unregistered, including unknown types, draws `NativeIslandPlaceholder`.
struct NativeIslandRegistry {

    private var builders: [String: (CanvasObject) -> AnyView] = [:]

    /// Computed, not a stored `static let`: the builders are `@MainActor` closures, not `Sendable`.
    static var placeholders: NativeIslandRegistry { NativeIslandRegistry() }

    init() {}

    mutating func register<Content: View>(
        _ type: String,
        @ViewBuilder content: @escaping (CanvasObject) -> Content
    ) {
        builders[type] = { AnyView(content($0)) }
    }

    func contains(_ type: String) -> Bool { builders[type] != nil }

    @ViewBuilder
    func content(for object: CanvasObject, entry: NativeIslandCatalog.Entry) -> some View {
        if let builder = builders[entry.type] {
            builder(object)
        } else {
            NativeIslandPlaceholder(entry: entry)
        }
    }
}

/// Also what an unknown island type shows: a board written by a newer build still opens and says what it carries.
struct NativeIslandPlaceholder: View {
    let entry: NativeIslandCatalog.Entry

    var body: some View {
        VStack(spacing: Space.xs) {
            Text(entry.isFallback ? "Unknown island" : entry.title)
                .font(Typography.label)
            Text(detail)
                .font(Typography.labelSmall)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(Space.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var detail: String {
        if entry.isFallback {
            let named = entry.type.isEmpty ? "this island" : "\u{201C}\(entry.type)\u{201D}"
            return "This version of Bicycle cannot draw \(named) yet."
        }
        return "Not connected yet."
    }
}

// MARK: - BridgeTable

/// A reference type in `@State`: the transport closure the coordinator keeps for life captures this table once.
@MainActor
final class BridgeTable {
    private var bridges: [String: IslandPageBridge] = [:]

    func bridge(for id: String) -> IslandPageBridge {
        if let existing = bridges[id] { return existing }
        let bridge = IslandPageBridge()
        bridges[id] = bridge
        return bridge
    }

    func remove(islandID: String) {
        bridges.removeValue(forKey: islandID)
    }
}

@MainActor
enum TaskAreaWiring {
    static func wire(_ coordinator: BoardCanvasCoordinator, model: AppModel) {
        BaseCanvasModel.glideDuration = {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.6
        }
        coordinator.taskRunState = { [weak model] task in
            guard let model else { return TaskRunState() }
            return runState(of: task, model: model)
        }
        coordinator.boardTasks = model.manager.boardTasks
        observe(coordinator, model: model)
    }

    /// "needs you" while a consent or question is open; "running" while a run is queued or running; else how the last run ended.
    static func runState(of task: BoardTask, model: AppModel) -> TaskRunState {
        let lookups = model.manager.lookups
        let workTasks = lookups.tasks.filter { $0.boardTaskID == task.id }
        let runIDs = Set(task.runIDs).union(workTasks.flatMap(\.runs))
        let runs = lookups.runs.filter { runIDs.contains($0.id) }
        let workIDs = Set(workTasks.map(\.id)).union(runs.map(\.taskID))
        let needsYou = model.consents.consents.contains { consent in
            guard consent.state == .open, let id = consent.task else { return false }
            return workIDs.contains(id)
        }
        let last = runs.filter { $0.outcome != nil }.max { ($0.finishedAt ?? $0.startedAt) < ($1.finishedAt ?? $1.startedAt) }
        return TaskRunState(running: runs.contains { !$0.state.isTerminal }, needsYou: needsYou, ended: last?.outcome)
    }

    private static func observe(_ coordinator: BoardCanvasCoordinator, model: AppModel) {
        withObservationTracking {
            _ = model.manager.lookups.runs.map(\.state)
            _ = model.manager.lookups.tasks.map(\.boardTaskID)
            _ = model.consents.consents.map(\.state)
        } onChange: { [weak coordinator, weak model] in
            Task { @MainActor in
                guard let coordinator, let model else { return }
                coordinator.refreshTaskAreas()
                observe(coordinator, model: model)
            }
        }
    }
}
