import Base
import Work
import SwiftUI
import WebKit

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var boardsToMove: [Board] = []
    @State private var moveAgent: Board.Agent = AppSettings.baseHarness

    /// Light or dark by the sky's clock, not the system setting.
    private var skyClock: SkyClock { SkyClock.shared }

    var body: some View {
        @Bindable var model = model

        ZStack {
            SkyView().ignoresSafeArea()
            DetailPane()
                .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        }
        .preferredColorScheme(skyClock.colorScheme)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        // `.toolbar(removing: .title)` would also pack the toolbar buttons left on macOS 15.
        .background(TransparentTitlebarChrome(extendsContent: false))
        .frame(minWidth: 520, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) { TopRightCluster() }
        .overlay { ControlPointerOverlay() }
        // The two CLIs offer different effort and permission options, so the pending verb reaches the sheet.
        .sheet(isPresented: $model.isShowingDispatchOptions) {
            let operationID = model.pendingDispatchOperationID ?? UUID()
            DispatchOptionsView(
                verb: model.pendingDispatchVerb,
                brief: model.pendingDispatchBrief,
                iterations: model.pendingDispatchIterations,
                operationID: operationID,
                defaults: model.pendingDispatchDefaults,
                routingMode: model.pendingDispatchRoutingMode,
                onConfirm: { operationID, choice in
                    model.confirmLookupDispatch(choice: choice, operationID: operationID)
                },
                onCancel: { model.cancelLookupDispatch() },
                onSelectionChange: { model.pendingDispatchSelection = $0 }
            )
            // Recreate so @State controls cannot submit the prior request's selection under the new id.
            .id(operationID)
        }
        .sheet(isPresented: $model.isShowingMenuResume) {
            NewBoardSheet(folder: model.lastFolder(), resuming: true)
        }
        .sheet(item: $model.shareSheetBoard) { board in
            ShareLinkSheet(board: board, model: model)
        }
        .sheet(isPresented: $model.isShowingStepFailure) {
            if let failure = model.stepFailure {
                StepFailureView(failure: failure,
                                onRetry: { model.retryFailedStep() },
                                onSkip: { model.skipFailedStep() },
                                onStop: { model.stopFailedStep() })
                    .id(failure.id)
            }
        }
        .sheet(isPresented: $model.isShowingPendingWorkflow) {
            if let pending = model.pendingWorkflow {
                WorkflowPlanSheet(pending: pending,
                                  onEdit: { model.updatePendingPlan($0) },
                                  onRun: { model.runPendingWorkflow() },
                                  onCancel: { model.cancelPendingWorkflow() },
                                  onSaveAs: { model.savePendingWorkflow(as: $0) },
                                  savedNames: model.savedWorkflowNames,
                                  onLoad: { model.loadSavedWorkflowIntoSheet($0) },
                                  onDelete: { model.deleteSavedWorkflow($0) })
                    .id(pending.id)
            }
        }
        .sheet(isPresented: $model.isShowingWorkflowQuestion) {
            if let question = model.workflowRunner.question {
                WorkflowQuestionView(question: question,
                                     onAnswer: { text, verdict in model.workflowRunner.answer(text, verdict: verdict) },
                                     onStop: { model.workflowRunner.stopWorkflow() })
                    .id(question.id)
            }
        }
        .onAppear {
            // The saved default can already differ from existing boards; ask once here until answered.
            guard boardsToMove.isEmpty,
                  let offer = BoardMovePrompt.automaticOffer(manager: model.manager) else { return }
            moveAgent = offer.agent
            boardsToMove = offer.boards
        }
        .boardMoveConfirmation(boards: $boardsToMove, destination: moveAgent,
                               move: { model.manager.moveBoards(to: moveAgent) },
                               decline: { AppSettings.setDeclinedBoardMove(moveAgent) })
    }
}

/// The red stop control exists only while recording. Dev mode only: bare `r` starts, pauses, resumes; `r r` stops.
struct DemoRecordingButton: View {
    @Bindable var recorder: DemoRecorder
    @State private var showingFailure = false
    @State private var keyMonitor: Any?

    var body: some View {
        HStack(spacing: Space.md) {
            if isRecording || isPaused {
                Button {
                    if isPaused { recorder.resume() } else { recorder.pause() }
                } label: {
                    Label(isPaused ? "Resume" : "Pause",
                          systemImage: isPaused ? "record.circle" : "pause.fill")
                }
                .buttonStyle(TopChromeButtonStyle())
                .help(pauseHelp)
            }

            Button {
                recorder.toggle(capturing: Self.recordingWindow)
            } label: {
                Label(recorder.statusTitle, systemImage: recorder.statusIcon)
            }
            .disabled(isBusy)
            .buttonStyle(TopChromeButtonStyle(tint: isRecording ? Palette.danger : nil))
            .help(help)
            .controlPointerTarget(ControlPointer.recordButton)

            if let url = recorder.lastRecordingURL {
                Button {
                    recorder.revealLastRecording()
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(TopChromeButtonStyle())
                .help("Show the saved demo in Finder")
                .accessibilityLabel("Show saved demo in Finder")
                .accessibilityHint(url.lastPathComponent)
            }
        }
        .onChange(of: recorder.state) { _, state in
            if case .failed = state { showingFailure = true }
        }
        .onAppear(perform: installKeyMonitor)
        .onDisappear(perform: removeKeyMonitor)
        .alert("Couldn’t record demo", isPresented: $showingFailure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failureMessage)
        }
    }

    private var isRecording: Bool {
        if case .recording = recorder.state { return true }
        return false
    }

    private var isPaused: Bool {
        if case .paused = recorder.state { return true }
        return false
    }

    /// App-local, so `r` reaches the recorder only while Canvas is frontmost; dev mode is read at key time.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [recorder] event in
            guard DevMode.shared.isOn, Self.isBareR(event) else { return event }
            return recorder.handleRKey(capturing: Self.recordingWindow) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// A focused `NSText` (field editor) or `WKWebView` counts as typing; AppKit cannot see focus inside a web page.
    private static func isBareR(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control])
        guard flags.isEmpty, !event.isARepeat, NSApp.isActive,
              event.charactersIgnoringModifiers?.lowercased() == "r" else { return false }
        return !isTyping(NSApp.keyWindow?.firstResponder)
    }

    private static func isTyping(_ responder: NSResponder?) -> Bool {
        if responder is NSText { return true }
        var view = responder as? NSView
        while let current = view {
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }

    /// Toolbar actions do not always make a window key or main, so resolve the visible document window.
    private static var recordingWindow: NSWindow? {
        NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: { $0.isVisible && !$0.isMiniaturized && $0.title == "Bicycle" })
            ?? NSApp.windows.first(where: { $0.isVisible && !$0.isMiniaturized && $0.contentView != nil })
    }

    private var isBusy: Bool {
        switch recorder.state {
        // A start can be waiting through a recovery backoff; keep the control live so it can be cancelled.
        case .finishing: true
        case .idle, .starting, .recording, .paused, .saved, .failed: false
        }
    }

    private var help: String {
        let keys = DevMode.shared.isOn
        switch recorder.state {
        case let .failed(message): return message
        case .idle, .saved:
            let base = "Record the screen Bicycle is on, microphone, and computer audio"
            return keys ? "\(base). R starts." : base
        case .starting: return "Preparing the demo recording"
        case .recording:
            return keys ? "Stop and save this demo recording. R pauses, R R stops."
                        : "Stop and save this demo recording"
        case .paused:
            return keys ? "Paused. Stop and save this demo recording. R resumes, R R stops."
                        : "Paused. Stop and save this demo recording"
        case .finishing: return "Finishing the demo recording"
        }
    }

    private var pauseHelp: String {
        let action = isPaused ? "Resume this demo recording" : "Pause this demo recording"
        return DevMode.shared.isOn ? "\(action) (R)" : action
    }

    private var failureMessage: String {
        if case let .failed(message) = recorder.state { return message }
        return "Bicycle could not finish the demo recording."
    }
}

/// Enter commits, Escape cancels, blank is refused, as in the board header's editor.
struct RenameField: View {
    @Binding var draft: String
    let commit: () -> Void
    let cancel: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Name", text: $draft)
            .textFieldStyle(.roundedBorder)
            .font(Typography.body)
            .focused($focused)
            .onSubmit {
                // `rename` and `setAlias` ignore blank, so committing would silently do nothing.
                if draft.trimmingCharacters(in: .whitespaces).isEmpty { cancel() } else { commit() }
            }
            .onExitCommand(perform: cancel)
            .onAppear { focused = true }
    }
}

// MARK: - Detail

private struct DetailPane: View {
    @Environment(AppModel.self) private var model
    @AppStorage("sidebarCollapsed") private var sidebarCollapsed = false

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 0) {
            // A board with a canvas must not sit inside a vertical ScrollView: the canvas pans and zooms itself.
            if let board = model.selectedBoard {
                BoardDetail(board: board)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                BoardSidebarDock(board: nil, canvas: nil, collapsed: $sidebarCollapsed) {
                ScrollView {
                    if !archiveCards.isEmpty {
                        // The session exited but its cards are on disk; keep them readable.
                        VStack(alignment: .leading, spacing: 4) {
                            Text(archiveName)
                                .font(Typography.paneTitle)
                            Text("This session is no longer running.")
                                .font(Typography.body)
                                .foregroundStyle(.secondary)
                        }
                        .padding(16)

                        OutcomeCardList(sessionID: model.selectedSessionID).frame(maxHeight: .infinity)

                        if let archived = model.selectedSessionID {
                            Divider()
                            TranscriptView(scope: .session(id: archived)).padding(Space.xxl)
                        }
                    } else {
                        ContentUnavailableView(
                            "No board selected",
                            systemImage: "square.on.square",
                            description: Text("Create a new board from the sidebar to start a fresh agent.")
                        )
                        .frame(maxHeight: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var archiveCards: [OutcomeCard] {
        model.outcomes.cards(for: model.selectedSessionID)
    }

    private var archiveName: String {
        if let id = model.selectedSessionID, let alias = model.manager.alias(forSessionID: id) {
            return alias
        }
        return archiveCards.first?.sessionName ?? "Archived session"
    }
}
