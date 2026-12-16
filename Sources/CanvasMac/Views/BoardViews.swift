import Base
import KnowledgeBase
import Runtime
import Stage
import CanvasAssembly
import Work
import AppKit
import SwiftUI

/// New boards always use the base harness selected in Settings.
struct NewBoardSheet: View {
    /// Optional so `ScreenSnapshots` can draw the sheet without the app's model.
    @Environment(AppModel.self) private var appModel: AppModel?
    private var model: AppModel { appModel! }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    @State private var cwd: String = ""
    @State private var name: String = ""
    @State private var funName = ""
    @State private var showingNewFolderSheet = false
    @State private var resuming: Bool
    @State private var sessions = FirstBoardSessions()
    @State private var chosenSession: RecentAgentSession?
    @State private var chatQuery = ""
    @FocusState private var searchFocused: Bool
    @State private var creating = false

    init(folder: String = "", resuming: Bool = false) {
        _cwd = State(initialValue: folder)
        _resuming = State(initialValue: resuming)
    }

    private static let chatCount = 50

    private static let resumableAgents: Set<HarnessID> = [.claude, .codex]

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxl) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("New Board").font(.system(size: 20, weight: .semibold))
                Text(resuming ? "Pick up a Claude Code or Codex chat where it left off."
                              : "A fresh board, with its own agent, in a folder.")
                    .font(Typography.body).foregroundStyle(.secondary)
            }

            folderRow

            HStack(spacing: 10) {
                FirstBoardCard(selected: !resuming, height: 64, choose: { withAnimation(.snappy) { resuming = false } }) {
                    FirstBoardActionBody(symbol: "plus", title: "Start fresh", detail: "An empty board")
                }
                FirstBoardCard(selected: resuming, height: 64, choose: { withAnimation(.snappy) { resuming = true } }) {
                    FirstBoardActionBody(symbol: "arrow.uturn.backward", title: "Resume a chat",
                                         detail: "Continue a past session")
                }
            }

            if resuming {
                chatList.transition(.opacity)
            } else {
                VStack(alignment: .leading, spacing: Space.sm) {
                    Text("Name").font(Typography.label).foregroundStyle(.secondary)
                    TextField("Name", text: $name, prompt: Text(defaultName))
                        .textFieldStyle(.plain)
                        .modifier(PillField())
                }
                .transition(.opacity)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).controlSize(.large)
                Button(resuming ? "Resume" : "Create") { create() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!canCreate)
            }
        }
        .padding(28)
        .frame(width: 520)
        .environment(\.cardPalette, scheme == .dark ? .dark : .light)
        .sheet(isPresented: $showingNewFolderSheet) {
            NewProjectFolderSheet(initialParent: cwd.isEmpty ? appModel?.selectedSession?.cwd : cwd) { folder in
                cwd = folder
            }
        }
        .onAppear {
            if cwd.isEmpty { cwd = appModel?.selectedSession?.cwd ?? "" }
            if funName.isEmpty { funName = BoardFunName.make(avoiding: appModel?.boards.map(\.name) ?? []) }
        }
        .task(id: resuming ? cwd : nil) { await loadChats() }
    }

    /// Fixed so the sheet does not jump as chats load or the search narrows them.
    private static let chatListHeight: CGFloat = 320

    private var folderRow: some View {
        HStack(spacing: Space.lg) {
            Image(systemName: "folder.fill").font(.system(size: 18)).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(cwd.isEmpty ? "No folder chosen" : (cwd as NSString).lastPathComponent)
                    .font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text(cwd.isEmpty ? "Choose where the board works" : (cwd as NSString).abbreviatingWithTildeInPath)
                    .font(Typography.label).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: Space.md)
            Menu("Change") {
                Button("Choose Folder…") { chooseFolder() }
                Button("New Folder…") { showingNewFolderSheet = true }
            }
            .menuStyle(.button)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder private var chatList: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            HStack(spacing: Space.md) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search chats", text: $chatQuery)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                if !chatQuery.isEmpty {
                    Button { chatQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .modifier(PillField())

            Group {
                if cwd.trimmingCharacters(in: .whitespaces).isEmpty {
                    chatListNote("Choose a folder to see its chats")
                } else if let all = sessions.shown {
                    let shown = matching(all)
                    if all.isEmpty {
                        chatListNote("No chats in this folder")
                    } else if shown.isEmpty {
                        chatListNote("No chats match \u{201C}\(chatQuery)\u{201D}")
                    } else {
                        ScrollView {
                            LazyVStack(spacing: Space.md) {
                                ForEach(shown) { session in chatCard(session) }
                            }
                            .padding(.vertical, Space.xxs)
                        }
                    }
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: Self.chatListHeight)
        }
        .onAppear { searchFocused = true }
    }

    private func chatListNote(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chatCard(_ session: RecentAgentSession) -> some View {
        FirstBoardCard(selected: chosenSession == session, height: 58, vertical: 10, grows: false,
                       choose: { chosenSession = session }) {
            VStack(alignment: .leading, spacing: Space.sm) {
                Text(session.title.isEmpty ? "Untitled chat" : session.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1).truncationMode(.tail)
                    .help(session.title)
                HStack(spacing: Space.sm) {
                    AgentMark(harness: session.harness, size: 13)
                    if let place = subfolder(of: session) {
                        Label(place, systemImage: "arrow.triangle.branch")
                            .lineLimit(1).truncationMode(.middle)
                            .help(session.cwd)
                    }
                    Spacer(minLength: 0)
                    Text(session.lastActivity, format: .relative(presentation: .named)).fixedSize()
                }
                .font(Typography.label)
                .foregroundStyle(.secondary)
            }
        }
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            chosenSession = session
            create()
        })
    }

    private func subfolder(of session: RecentAgentSession) -> String? {
        let folder = (cwd as NSString).standardizingPath
        let ran = (session.cwd as NSString).standardizingPath
        guard ran != folder else { return nil }
        return (ran as NSString).lastPathComponent
    }

    private func matching(_ all: [RecentAgentSession]) -> [RecentAgentSession] {
        let words = chatQuery.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return all }
        return all.filter { session in
            let text = (session.title + " " + session.cwd).lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    private func loadChats() async {
        guard resuming else { return }
        let folder = cwd.trimmingCharacters(in: .whitespaces)
        chosenSession = nil
        guard !folder.isEmpty else { return }
        await sessions.load(harnesses: Self.resumableAgents, inFolder: folder, count: Self.chatCount)
    }

    private var defaultName: String {
        funName.isEmpty ? "Board" : funName
    }

    private var canCreate: Bool {
        guard !creating, !cwd.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        return !resuming || chosenSession != nil
    }

    private func create() {
        if resuming, let session = chosenSession {
            creating = true
            Task {
                await model.createBoard(resuming: session, source: "sidebar_resume")
                dismiss()
            }
            return
        }
        // Leaving the placeholder lets Canvas rename the board later; typing anything means it never will.
        let typed = name.trimmingCharacters(in: .whitespaces)
        let finalName = typed.isEmpty ? defaultName : typed
        let autoNamed = typed.isEmpty
        let board = Board.headless(name: finalName, cwd: cwd, agent: AppSettings.baseHarness)
        let created = model.manager.createBoard(name: board.name, cwd: board.cwd, target: board.target,
                                                autoNamed: autoNamed)
        ProductAnalytics.shared.boardCreated(created, source: "sidebar")
        dismiss()
    }

    private func chooseFolder() {
        if let path = FolderPicker.choose(startingAt: cwd) { cwd = path }
    }
}

/// Separate from board creation: canceling the board leaves the folder behind on purpose.
struct NewProjectFolderSheet: View {
    @Environment(\.dismiss) private var dismiss

    let onCreated: (String) -> Void
    @State private var parent: String
    @State private var folderName = ""
    @State private var error: String?

    init(initialParent: String?, onCreated: @escaping (String) -> Void) {
        self.onCreated = onCreated
        _parent = State(initialValue: initialParent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? initialParent!
            : NSHomeDirectory())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxl) {
            Text("New project folder").font(Typography.title)

            HStack {
                TextField("Parent folder", text: $parent)
                    .textFieldStyle(.roundedBorder)
                Button("Choose…") { chooseParent() }
            }

            TextField("Folder name", text: $folderName)
                .textFieldStyle(.roundedBorder)
                .onSubmit(create)

            if let error {
                Text(error)
                    .font(Typography.label)
                    .foregroundStyle(Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create Folder", action: create)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(Space.xxxl)
        .frame(width: 460)
    }

    private func chooseParent() {
        if let path = FolderPicker.choose(startingAt: parent, title: "Choose Parent Folder", prompt: "Choose Parent") {
            parent = path
        }
    }

    private func create() {
        let trimmedName = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName != ".", trimmedName != "..",
              !trimmedName.contains("/")
        else {
            error = "Enter a folder name without a slash."
            return
        }

        let parentURL = URL(fileURLWithPath: parent, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parentURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            error = "Choose an existing parent folder."
            return
        }

        let newFolder = parentURL.appendingPathComponent(trimmedName, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: newFolder.path) else {
            error = "A folder with that name already exists."
            return
        }

        do {
            try FileManager.default.createDirectory(at: newFolder, withIntermediateDirectories: false)
            onCreated(newFolder.path)
            dismiss()
        } catch {
            self.error = "Could not create this folder: \(error.localizedDescription)"
        }
    }
}

struct BoardSettingsSheet: View {
    let board: Board
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxl) {
            Text(board.name).font(Typography.title)

            VStack(alignment: .leading, spacing: Space.md) {
                Text("Keywords").font(Typography.label).foregroundStyle(.secondary)
                KeywordsField(keywords: board.keywords ?? [], following: AppSettings.recognitionKeywords) { keywords in
                    model.manager.setKeywords(of: board, to: keywords)
                }
                Text("Words Bicycle should listen for on this board, like names and product terms. "
                     + "One per line. They are added to the keywords in Settings and take effect "
                     + "on your next conversation.")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xxxl)
        .frame(width: 460)
    }
}

/// A sheet, not an alert: it must list what goes and that the folder stays, which makes the button safe to press.
struct DeleteBoardSheet: View {
    let board: Board
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxl) {
            Text("Delete \(board.name)?").font(Typography.title)

            Text("This cannot be undone.")
                .font(Typography.body)
                .foregroundStyle(Palette.danger)

            VStack(alignment: .leading, spacing: Space.md) {
                Text("What goes").font(Typography.label).foregroundStyle(.secondary)
                bullet("Its canvas and every island on it")
                bullet("Its activity history — the conversation, the briefs it sent and the background tasks it ran")
                bullet("Its outcome cards, and the name you gave its session")
            }

            Divider()

            VStack(alignment: .leading, spacing: Space.md) {
                Text("What stays").font(Typography.label).foregroundStyle(.secondary)
                bullet(board.cwd)
                bullet("Any Claude or Codex transcript this board worked through, which lives on disk outside Bicycle")
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Delete Board") {
                    model.deleteBoard(board)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(Palette.danger)
            }
        }
        .padding(Space.xxxl)
        .frame(width: 460)
    }

    /// Two labels, not a `Label`: DESIGN.md forbids decorative icons.
    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.md) {
            Text("·").font(Typography.body).foregroundStyle(.secondary)
            Text(text)
                .font(Typography.body)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct ClearBoardSheet: View {
    let board: Board
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var clearMemory = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxl) {
            Text("Clear this board?").font(Typography.title)

            Text("This can't be undone.")
                .font(Typography.body)
                .foregroundStyle(Palette.danger)

            VStack(alignment: .leading, spacing: Space.md) {
                Text("What goes").font(Typography.label).foregroundStyle(.secondary)
                bullet("The transcript and the voice conversation, including what the voice agent remembers of it")
                bullet("Every island and drawing on the board")
                bullet("The Activity list and its runs")
                bullet("The files in play")
                bullet("The board's conversation memory: its notes on what was on the board and its agents' answers")
                Text("A voice turn in progress and this board's background tasks are stopped first.")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle(isOn: $clearMemory) {
                Text("Also clear the knowledge base — Bicycle forgets what it learned about this project and rebuilds it (takes a few minutes).")
                    .font(Typography.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox)

            Divider()

            VStack(alignment: .leading, spacing: Space.md) {
                Text("What stays").font(Typography.label).foregroundStyle(.secondary)
                bullet("The board, its name and its folder")
                bullet("The agent it works with, and its settings")
                if !clearMemory {
                    bullet("What Bicycle learned about this project")
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Clear Board", role: .destructive) {
                    model.clearBoard(board, memory: clearMemory)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(Palette.danger)
            }
        }
        .padding(Space.xxxl)
        .frame(width: 460)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.md) {
            Text("·").font(Typography.body).foregroundStyle(.secondary)
            Text(text)
                .font(Typography.body)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The canvas stays mounted, hidden, in Chat mode so islands, web views and the draw tool survive the switch.
struct BoardDetail: View {
    let board: Board
    @Environment(AppModel.self) private var model

    @State private var confirmingClear = false
    @State private var previewStartFailures: [String: String] = [:]

    @AppStorage("sidebarCollapsed") private var sidebarCollapsed = false

    @State private var canvasCoordinator: BoardCanvasCoordinator?

    init(board: Board) {
        self.board = board
    }

    private var session: AgentSession? { model.session(for: board) }

    var body: some View {
        canvasMode
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .sheet(isPresented: $confirmingClear) { ClearBoardSheet(board: board) }
    }

    // MARK: - Canvas mode

    private var canvasMode: some View {
        BoardSidebarDock(board: board, canvas: canvasCoordinator?.canvas, collapsed: $sidebarCollapsed) {
            if model.manager.hasFilesPanel(board) {
                BoardFilesDock(board: board) { canvasWithTerminal }
            } else {
                canvasWithTerminal
            }
        }
    }

    private var canvasWithTerminal: some View {
        BoardTerminalDock(board: board) {
            canvasPane
                .overlay(alignment: .top) { loopStrip }
        }
    }

    /// One source of island chips for every transcript on this board.
    private var islandLinks: IslandLinks { IslandLinks(title: islandTitle, open: openIsland) }

    private func islandTitle(_ id: String) -> String? {
        guard let object = canvasCoordinator?.canvas.islands.first(where: { $0.id == id && $0.kind == .island })
        else { return nil }
        return object.label
            ?? NativeIslandCatalog.entry(for: object.island?.islandType ?? NativeIslandCatalog.excalidraw.type).title
    }

    private func openIsland(_ id: String) {
        guard let canvas = canvasCoordinator?.canvas else { return }
        if canvas.focusedIslandID != nil { canvas.unfocus("chip opened an island") }
        if canvas.fit(id) { canvas.flash(id) }
    }

    // MARK: - The loop

    @ViewBuilder
    private var loopStrip: some View {
        if session == nil {
            unavailableSessionPane
                .padding(.horizontal, Space.xxl)
                .padding(.vertical, Space.xl)
                .frame(maxWidth: 560)
                .glassPanel(RoundedRectangle(cornerRadius: Space.xxl, style: .continuous))
                .padding(.top, Self.belowPicker)
        }
    }

    private static let belowPicker: CGFloat = 76

    // MARK: - The native islands

    /// Built here, not in `BoardCanvasScreen`, so the screen stays generic.
    private var nativeIslands: NativeIslandRegistry {
        var islands = NativeIslandRegistry()
        islands.register(NativeIslandCatalog.activity.type) { _ in
            ActivityIslandView(session: session, boardID: board.id, onCancel: cancelAction)
        }
        islands.register(NativeIslandCatalog.talk.type) { _ in
            TalkIslandView(session: session, voice: model.voice)
        }
        islands.register(NativeIslandCatalog.debug.type) { _ in
            DebugIslandView(session: session, voice: model.voice, boardID: board.id)
        }
        islands.register(NativeIslandCatalog.guideFirstBoard.type) { _ in
            GuideFirstBoardIsland(model: model.guideTourV2.firstBoardModel(board.id))
        }
        islands.register(NativeIslandCatalog.preview.type) { object in
            if let descriptor = object.island?.preview {
                previewIsland(islandID: object.id, descriptor: descriptor)
            } else {
                Text("Preview details are missing")
                    .font(Typography.labelSmall)
                    .foregroundStyle(.secondary)
                    .padding(Space.md)
            }
        }
        return islands
    }

    /// `BoardCanvasScreen` is compared on this, so the canvas re-evaluates only when these change.
    private var islandInputs: BoardCanvasScreen.IslandInputs {
        BoardCanvasScreen.IslandInputs(session: session,
                                       hasCoordinator: canvasCoordinator != nil,
                                       previewStartFailures: previewStartFailures)
    }

    private func walkPullRequest(islandID: String, descriptor: PreviewDescriptor) -> (@MainActor () -> Void)? {
        guard islandID.hasPrefix("preview-paste-"),
              PullRequestRef.first(in: descriptor.url.absoluteString) != nil else { return nil }
        let boardID = board.id
        return { [model] in model.walkPullRequest(boardID: boardID, islandID: islandID) }
    }

    // MARK: - Served previews

    @ViewBuilder
    private func previewIsland(islandID: String, descriptor: PreviewDescriptor) -> some View {
        let viewportChange: @MainActor @Sendable (PreviewViewport) -> Void = { viewport in
            if let coordinator = model.canvasRegistry.coordinator(for: board.id) {
                _ = try? coordinator.updatePreviewViewport(islandID, viewport: viewport)
            }
        }
        if descriptor.recipe != nil {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                PreviewIslandView(descriptor: descriptor,
                                  served: servedPreview(islandID: islandID, descriptor: descriptor), islandID: islandID,
                                  boardID: board.id,
                                  isActive: canvasCoordinator?.canvas.islandInViewID == islandID,
                                  compact: canvasCoordinator?.canvas.presentedIslandID == islandID,
                                  onSelection: { selection in
                    if let selection {
                        model.canvasRegistry.coordinator(for: board.id)?.canvas.capture(islandID)
                        model.boardContextProvider.setPreviewSelection(selection, for: board.id)
                    }
                    else { model.boardContextProvider.clearPreviewSelection(islandID: islandID, for: board.id) }
                },
                                  onPageLoaded: { keepLoadedPage($0, islandID: islandID) },
                                  onPageFailed: { model.pastedPageFailed($0, islandID: islandID) },
                                  onViewportChange: viewportChange)
            }
        } else {
            PreviewIslandView(descriptor: descriptor, islandID: islandID, boardID: board.id,
                isActive: canvasCoordinator?.canvas.islandInViewID == islandID,
                compact: canvasCoordinator?.canvas.presentedIslandID == islandID,
                onSelection: { selection in
                    if let selection {
                        model.canvasRegistry.coordinator(for: board.id)?.canvas.capture(islandID)
                        model.boardContextProvider.setPreviewSelection(selection, for: board.id)
                    }
                    else { model.boardContextProvider.clearPreviewSelection(islandID: islandID, for: board.id) }
                },
                reconnect: px0Reconnect(islandID: islandID, descriptor: descriptor),
                onNavigate: { url in
                    _ = try? model.canvasRegistry.coordinator(for: board.id)?
                        .repointPreview(islandID, url: url)
                },
                onPageLoaded: { keepLoadedPage($0, islandID: islandID) },
                onPageFailed: { model.pastedPageFailed($0, islandID: islandID) },
                onWalkPullRequest: walkPullRequest(islandID: islandID, descriptor: descriptor),
                onViewportChange: viewportChange)
        }
    }

    /// Every loaded page becomes the board's knowledge base document for its URL, from the rendered page, never a second fetch.
    private func keepLoadedPage(_ page: LoadedPreviewPage, islandID: String) {
        model.guideTourV2.pageLoaded(boardID: board.id, url: page.url, title: page.title, text: page.text)
        model.pastedPageLoaded(page, islandID: islandID)
        IslandPageTitles.shared.set(page.title, for: islandID)
        BicycleDocsBoard.pageLoaded(model, page: page, boardID: board.id)
        guard let archivist = model.manager.archivist else { return }
        let boardID = board.id
        AppModel.trace("preview page loaded board=\(boardID.uuidString.prefix(8)) url=\(page.url.absoluteString) "
                       + "chars=\(page.text.count); keeping it in the knowledge base")
        Task.detached(priority: .utility) {
            archivist.savePage(boardID: boardID, url: page.url, title: page.title, text: page.text)
        }
    }

    /// A px0 island outlives its px0 (all stop at quit), so a failed load asks for a live one.
    private func px0Reconnect(islandID: String, descriptor: PreviewDescriptor) -> (@MainActor () async -> Bool)? {
        guard Px0Server.isPx0Island(islandID, descriptor: descriptor) else { return nil }
        let model = model
        let boardID = board.id
        return { await model.reconnectPx0Island(islandID, descriptor: descriptor, boardID: boardID) }
    }

    private func servedPreview(islandID: String, descriptor: PreviewDescriptor) -> ServedPreviewState? {
        guard descriptor.recipe != nil else { return nil }
        let supervisor = model.serveSupervisor
        let holder = ServeHolder(boardID: board.id, token: islandID)
        let key = supervisor.key(for: holder)
        if key == nil, let waiting = slidesSetupState(descriptor) { return waiting }
        let status: ServeStatus
        if let key {
            status = supervisor.status(key)
        } else if let reason = previewStartFailures[islandID] {
            status = .failed(reason)
        } else {
            status = .stopped
        }
        let label = "Preview — \(descriptor.title.prefix(48))"
        let deck = model.deckFolder(descriptor)
        var apply: (@MainActor () -> Void)?
        if let deck, model.slideApplies[SlidesSetup.key(deck)] != nil {
            apply = { model.applySlideComments(folder: deck) }
        }
        return ServedPreviewState(
            status: status,
            logTail: key.map { supervisor.logTail($0, lines: 8) } ?? [],
            stop: {
                if let key = supervisor.key(for: holder) { supervisor.stop(key) }
            },
            restart: { restartServedPreview(holder: holder, label: label) },
            start: {
                if supervisor.key(for: holder) != nil {
                    restartServedPreview(holder: holder, label: label)
                } else {
                    previewStartFailures[islandID] = nil
                    model.servedAutoStart.noteStarted(islandID: islandID, boardID: board.id)
                    servedPreviewStarted(model.previewHandoffs.start(islandID: islandID, boardID: board.id),
                                         islandID: islandID, label: label)
                }
            },
            secondaryTitle: apply == nil ? nil : Decide.ServeControl.applyComments.buttonTitle,
            secondary: apply
        )
    }

    private func slidesSetupState(_ descriptor: PreviewDescriptor) -> ServedPreviewState? {
        guard let recipe = descriptor.recipe, recipe.kind == .openSlide, let projectPath = descriptor.projectPath,
              let folder = try? recipe.resolved(projectRoot: projectPath).folder,
              let state = model.slidesSetup.waitingState(folder: folder) else { return nil }
        let setup = model.slidesSetup
        let status: ServeStatus
        let note: String
        switch state {
        case let .failed(reason):
            status = .failed(reason)
            note = reason
        case let .needsNode(reason):
            // Canvas never installs Node.
            return ServedPreviewState(status: .failed(reason), logTail: [], stop: {}, restart: {},
                                      start: { setup.retry() }, note: reason, startTitle: "Check again",
                                      secondaryTitle: "Download Node.js",
                                      secondary: { NSWorkspace.shared.open(SlidesSetup.nodeDownloadURL) })
        case let .working(phase):
            status = .starting
            note = phase.rawValue + "…"
        case .idle, .ready:
            status = .starting
            note = SlidesWorkspace.Phase.settingUp.rawValue + "…"
        }
        return ServedPreviewState(status: status, logTail: setup.logTail(lines: 8),
                                  stop: {}, restart: {}, start: { setup.retry() },
                                  note: note, startTitle: "Retry")
    }

    private func restartServedPreview(holder: ServeHolder, label: String) {
        let supervisor = model.serveSupervisor
        guard let key = supervisor.key(for: holder) else { return }
        do {
            try supervisor.restart(key)
        } catch {
            model.manager.notifications.post(sessionLabel: label, kind: .error,
                                             detail: "preview not started — \(error)")
        }
    }

    /// The holder is already released, so a failed Start keeps the island visibly failed.
    private func servedPreviewStarted(_ outcome: PreviewHandoffDriver.Outcome, islandID: String, label: String) {
        switch outcome {
        case let .rejected(message), let .unavailable(message):
            previewStartFailures[islandID] = message.replacingOccurrences(of: "preview not started — ", with: "")
            model.manager.notifications.post(sessionLabel: label, kind: .error, detail: message)
        case .registered, .updated:
            previewStartFailures[islandID] = nil
        case let .needsConsent(command, folder):
            let boardID = board.id
            model.manager.notifications.ask(
                sessionLabel: label, detail: "Run `\(command)` in \(folder)?", actions: [.run, .notNow]
            ) { action in
                guard action == .run else { return }
                servedPreviewStarted(model.previewHandoffs.startApproved(islandID: islandID, boardID: boardID),
                                     islandID: islandID, label: label)
            }
        case .ignored:
            break
        }
    }

    // MARK: - The canvas, which is the pane

    private var canvasPane: some View {
        // The chat pane is an optional first child so the canvas keeps its identity when it comes and goes.
        GeometryReader { geometry in
            let chat = model.guideTourV2.chatPane(on: board.id)
            HStack(spacing: 0) {
                if let chat {
                    ReplayChatPane(content: chat)
                        .frame(width: ReplayChatPane.width(in: geometry.size.width))
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                ZStack(alignment: .bottom) {
                    // Keyed on the clear count: Clear Board rebuilds the canvas from the emptied journal.
                    BoardCanvasScreen(board: board, nativeIslands: nativeIslands,
                                      islandInputs: islandInputs,
                                      onClearBoard: { confirmingClear = true },
                                      onCoordinator: { canvasCoordinator = $0 })
                        .equatable()
                        .id("\(board.id.uuidString)-\(model.manager.clearGeneration(for: board.id))")
                        .frame(maxWidth: .infinity,
                               maxHeight: .infinity,
                               alignment: .top)
                    // Its own view, so partial transcripts and reply tokens re-render only the controls.
                    BoardVoiceControls(board: board, session: session, scope: transcriptScope,
                                       besideMic: canvasCoordinator?.canvas.presentedIslandID != nil,
                                       islandLinks: islandLinks)
                        .padding(.bottom, Space.xxxl)
                }
            }
            .animation(.easeOut(duration: 0.18), value: chat != nil)
        }
        .overlay {
            ReplayReadyCallToAction(boardID: board.id)
        }
        .overlay(alignment: .topTrailing) {
            TourDocsCard()
                .animation(.easeOut(duration: 0.2), value: model.guideTourV2.showsDocsCard)
        }
        // Pinned to the pane, not an island, so a blocked agent's question cannot be panned or zoomed away.
        .overlay(alignment: .top) {
            BoardPermissionOverlay(broker: model.manager.permissions,
                                   sessionID: board.sessionID)
                .padding(.top, Self.belowPicker)
        }
        // Yields the slot to a permission question.
        .overlay(alignment: .top) {
            PasteToast(banner: model.pasteBanner, boardID: board.id,
                       suppressed: isAskingPermission)
                .padding(.top, Self.belowPicker + pasteStripClearance)
        }
        .overlay(alignment: .top) {
            PermissionAskToasts(asks: PermissionAsks.shared)
                .padding(.top, Self.belowPicker + pasteStripClearance)
        }
        .overlay(alignment: .top) {
            PasteTrayStrip(tray: model.pasteTray, boardID: board.id,
                           onOpen: { model.openPaste($0, boardID: board.id) },
                           onRemove: { model.removePaste($0, boardID: board.id) })
                .padding(.horizontal, Space.xxl)
                .padding(.top, Self.belowPicker)
        }
        // Islands in view keep clear of the
        // paste strip (`BaseCanvasModel.topOverlayInset`).
        .onChange(of: pasteStripClearance, initial: true) { _, strip in
            let inset = strip > 0
                ? Double(Self.belowPicker + strip + Space.sm) - BaseCanvasModel.presentTopInset : 0
            canvasCoordinator?.canvas.topOverlayInset = max(0, inset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var pasteStripClearance: CGFloat {
        model.pasteTray.items(for: board.id).isEmpty ? 0 : PasteTrayStrip.height
    }

    private var isAskingPermission: Bool {
        model.manager.permissions.pending.contains { $0.source.sessionID == board.sessionID }
    }

    /// Falls back to the board itself so an exited session's history still shows.
    private var transcriptScope: ConversationScope {
        if let session { return model.manager.conversationScope(for: session) }
        return .board(id: board.id, sessionID: board.sessionID)
    }

    /// Only headless runs can be cancelled; a socket-injected session is not Canvas's child.
    private var cancelAction: ((String) -> Void)? {
        guard case .headless = board.target else { return nil }
        return { token in model.manager.cancelHeadlessWork(token: token) }
    }

    // MARK: - Legacy attached sessions

    private var unavailableSessionPane: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Label("The session this board is attached to is no longer running.",
                  systemImage: "exclamationmark.triangle")
                .font(Typography.body)
                .foregroundStyle(Palette.warning)
            Text("Its history and outcome cards are still here. Create a new board to continue with a fresh agent.")
                .font(Typography.label)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Separate view so live voice state re-renders only this, not the board and its islands.
struct BoardVoiceControls: View {
    let board: Board
    let session: AgentSession?
    let scope: ConversationScope
    var besideMic = false
    var islandLinks: IslandLinks? = nil

    @Environment(AppModel.self) private var model
    @State private var typing = false

    var body: some View {
        if besideMic {
            // The buttons hold the centre; the captions hang off their left edge and grow leftwards.
            buttons.overlay(alignment: .leading) {
                captionsAndGeneration
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: VoiceCaption.maxWidth, alignment: .trailing)
                    .alignmentGuide(.leading) { $0[.trailing] + Space.xxl }
            }
        } else {
            VStack(spacing: Space.xl) {
                captionsAndGeneration
                buttons
            }
        }
    }

    private var captionsAndGeneration: some View {
        VStack(spacing: Space.sm) {
            FinishedResultNotice(boardID: board.id)
            captions
            GenerationStatusPill(boardID: board.id)
        }
    }

    @ViewBuilder
    private var captions: some View {
        if let message = model.guideTourV2.caption(on: board.id),
           model.guideTourV2.chatPane(on: board.id) == nil {
            VStack(spacing: Space.lg) {
                VoiceCaption(speaker: "You said", text: message, speaking: false)
                    .padding(.horizontal, Space.xxl)
                voiceCaption
            }
        } else {
            voiceCaption
        }
    }

    private var buttons: some View {
        VStack(spacing: Space.md) {
            if typing {
                // One text field per board, so a field still editing A's text never writes into B.
                TypedTurnEntry(board: board, islandLinks: islandLinks)
                    .id(board.id)
            }
            pillRow
            HStack(alignment: .bottom, spacing: Space.xxl) {
                resumeTourButton
                muteButton
                // Wispr mode: Wispr's key starts the call, so the mic shows only as end-call.
                if !model.wisprMode.isEnabled || model.voice.isConversationActive(for: scope) {
                    micButton
                }
                keyboardButton
            }
        }
    }

    /// The open ask's actions, else a new board's starters (`AppModel.pillRow`).
    @ViewBuilder
    private var pillRow: some View {
        switch model.pillRow(board: board) {
        case let .ask(ask):
            NextActionView(ask: ask)
        case let .starters(pills):
            NextActionRow(items: pills.map { pill in
                (label: pill.label, primary: false, press: { model.pressStarter(pill, board: board) })
            })
        case .none:
            EmptyView()
        }
    }

    /// Typing a turn sits beside the board's mic.
    private var keyboardButton: some View {
        Button {
            typing.toggle()
        } label: {
            Image(systemName: "keyboard")
                .font(Typography.paneTitle)
                .foregroundStyle(typing ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
                .frame(width: 56, height: 56)
                .background(.regularMaterial)
                .clipShape(Circle())
                .overlay(Circle().stroke(.quaternary, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(typing ? "Hide the text box" : "Type a message")
        .accessibilityLabel("Type a message")
    }

    /// A call stopped during the guide tour holds the tour until restarted.
    @ViewBuilder
    private var resumeTourButton: some View {
        if let session, model.guideTourV2.showsResume(on: board.id) {
            Button {
                Task { await model.guideTourV2.resumePressed(boardID: board.id, session: session) }
            } label: {
                Label("Resume tour", systemImage: "play.fill")
                    .font(Typography.paneTitle)
                    .foregroundStyle(Palette.onAccent)
                    .padding(.horizontal, Space.xxl)
                    .frame(height: 56)
                    .background(Color.accentColor)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(.quaternary, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Start the call again and carry on with the tour")
            .accessibilityLabel("Resume tour")
        }
    }

    // MARK: - The voice caption

    /// The reply text is cut to the played seconds, never less than `spokenAssistantResponse`; model text alone runs ahead of the audio.
    @ViewBuilder
    private var voiceCaption: some View {
        if model.voice.isConversationActive(for: scope)
            || (model.guideTourV2.showsCall(on: board.id) && model.voice.conversation.status == .live) {
            let conversation = model.voice.conversation
            let spoken = conversation.spokenAssistantResponse
            let heard = conversation.partialTranscript
            if !spoken.isEmpty {
                SpokenReplyCaption(
                    reply: conversation.assistantResponse,
                    spoken: spoken,
                    playing: conversation.state == .speaking,
                    playedSeconds: { model.voice.replyPlayedSeconds })
                    .padding(.horizontal, Space.xxl)
            } else if let line = conversation.spokenLine,
                      !(Self.isHearing(conversation.state) && !heard.isEmpty) {
                SpokenReplyCaption(
                    reply: line.text,
                    spoken: "",
                    playing: true,
                    playedSeconds: { Date().timeIntervalSince(line.startedAt) })
                    .id(line.id)
                    .padding(.horizontal, Space.xxl)
            } else if !heard.isEmpty, let userSpeaking = Self.userTurn(
                conversation.state,
                replyPending: conversation.assistantResponseIsGenerating
                    || !conversation.assistantResponse.isEmpty) {
                VoiceCaption(speaker: "You", text: heard, speaking: userSpeaking)
                    .padding(.horizontal, Space.xxl)
            } else {
                VoiceCaption(speaker: "Bicycle",
                             text: model.wisprMode.isEnabled ? "Wispr is listening"
                                 : conversation.isMicMuted ? "Muted" : "Listening",
                             speaking: false)
                    .padding(.horizontal, Space.xxl)
            }
        }
    }

    /// `nil` once Canvas is replying or the reply is committed, so the last turn's words do not read as a new turn.
    private static func userTurn(_ state: ConversationState, replyPending: Bool) -> Bool? {
        switch state {
        case .hearing: true
        case .thinking: false
        case .speaking: replyPending ? false : nil
        case .off, .listening, .confirming: nil
        }
    }

    private static func isHearing(_ state: ConversationState) -> Bool {
        if case .hearing = state { return true }
        return false
    }

    // MARK: - The mic button

    /// Calls the same seam and readiness as `VoicePanel.talkControl` so the two never disagree.
    @ViewBuilder
    private var micButton: some View {
        if let session {
            let control = model.voice.conversation.control(readiness: micReadiness)
            // One stop button; cuts a reply if there is one, else ends the call.
            let cutsReply = model.voice.canCutReply(for: scope)
            let label = cutsReply ? "Stop speaking"
                : control.isEnabled ? "Start voice conversation" : (control.detail ?? control.title)
            Button {
                if cutsReply {
                    model.voice.cutReply()
                } else {
                    Task { await model.voice.toggleConversation(session: session, repoPath: session.cwd) }
                }
            } label: {
                Image(systemName: control.systemImage)
                    .font(Typography.paneTitle)
                    .foregroundStyle(Palette.onAccent)
                    .frame(width: 56, height: 56)
                    .background(Color.accentColor)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(.quaternary, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .disabled(!control.isEnabled)
            .opacity(control.isEnabled ? 1 : 0.5)
            .help(label)
            .accessibilityLabel(label)
        }
    }

    /// Muting does not cut a reply; the Stop button does.
    @ViewBuilder
    private var muteButton: some View {
        if model.voice.canMute(for: scope) {
            let muted = model.voice.isMicMuted
            Button {
                model.voice.toggleMute()
            } label: {
                Image(systemName: muted ? "mic.slash.fill" : "mic.fill")
                    .font(Typography.paneTitle)
                    .foregroundStyle(muted ? AnyShapeStyle(Palette.danger) : AnyShapeStyle(.primary))
                    .frame(width: 56, height: 56)
                    .background(.regularMaterial)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(.quaternary, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(muted ? "Unmute" : "Mute")
            .accessibilityLabel(muted ? "Unmute" : "Mute")
        }
    }

    /// Same readiness as `VoicePanel.readiness`, so the two buttons never disagree.
    private var micReadiness: ConversationPresentation.Readiness {
        let readiness = BoardContextState.readiness(model.voice.conversationReadiness,
                                                    context: model.manager.contextState(for: board.id))
        if readiness == .ready { LaunchClock.noteBoardUsable(board.id) }
        return readiness
    }
}

/// On Bicycle streaming `spokenAssistantResponse` only holds the first chunk, so this estimates heard text from played seconds on a 0.1 s timer.
struct SpokenReplyCaption: View {
    let reply: String
    /// The caption never shows less than this.
    let spoken: String
    let playing: Bool
    /// Read on the tick, not observed.
    let playedSeconds: () -> Double?

    /// Keeps the caption from shrinking when the player clears its count. Mutated during render on purpose: a cache nothing observes.
    private final class Shown { var text = "" }
    @State private var shown = Shown()

    var body: some View {
        if playing {
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                VoiceCaption(speaker: "Bicycle", text: heardText(), speaking: true)
            }
        } else {
            VoiceCaption(speaker: "Bicycle", text: reply.isEmpty ? spoken : reply, speaking: true)
        }
    }

    private func heardText() -> String {
        let text = Self.heardReply(reply, spoken: spoken, playedSeconds: playedSeconds(),
                                   charactersPerSecond: BicycleCloudSpeechSession.fallbackCharactersPerSecond)
        if reply.hasPrefix(shown.text), shown.text.count > text.count { return shown.text }
        shown.text = text
        return text
    }

    static func heardReply(_ reply: String, spoken: String, playedSeconds: Double?,
                           charactersPerSecond: Double) -> String {
        guard let playedSeconds else { return spoken }
        let count = Int(max(0, playedSeconds) * charactersPerSecond)
        let heard: Substring
        if count >= reply.count {
            heard = Substring(reply)
        } else {
            let end = reply.index(reply.startIndex, offsetBy: count)
            if reply[end].isWhitespace {
                heard = reply[..<end]
            } else if let space = reply[..<end].lastIndex(where: \.isWhitespace) {
                heard = reply[..<space]
            } else {
                heard = ""
            }
        }
        let text = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > spoken.count ? text : spoken
    }
}

struct PreviewEntrySheet: View {
    let board: Board

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = "http://127.0.0.1:3000"
    @State private var title = "Preview"
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxl) {
            Text("Open preview").font(Typography.title)
            Text("Open an HTTPS webpage or a local development site on this board. Local servers must already be running.")
                .font(Typography.label)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: Space.xs) {
                Text("URL").font(Typography.label)
                TextField("http://127.0.0.1:3000", text: $urlText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(open)
            }

            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Name").font(Typography.label)
                TextField("Preview", text: $title)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(open)
            }

            if let error {
                Text(error)
                    .font(Typography.label)
                    .foregroundStyle(Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Open preview", action: open)
                    .buttonStyle(.borderedProminent)
                    .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xxxl)
        .frame(width: 460)
    }

    private func open() {
        let rawURL = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let trust = try PreviewTrust.forUserEnteredURL(rawURL)
            let url = try trust.validatedURL(rawURL)
            guard let coordinator = model.canvasRegistry.coordinator(for: board.id) else {
                error = "The board is not ready yet. Try again in a moment."
                return
            }
            try coordinator.revealPreview(
                url: url.absoluteString,
                title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Preview" : title,
                projectPath: board.cwd,
                taskID: nil,
                viewport: .desktop,
                trust: trust
            )
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// The persistent web surface: cookies and local storage survive restarts.
struct WebViewEntrySheet: View {
    let board: Board

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = "https://"
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxl) {
            Text("Open web view").font(Typography.title)
            Text("Open any https webpage on this board as an in-app browser tab. It stays signed in across restarts.")
                .font(Typography.label)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: Space.xs) {
                Text("URL").font(Typography.label)
                TextField("https://example.com", text: $urlText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(open)
            }

            if let error {
                Text(error)
                    .font(Typography.label)
                    .foregroundStyle(Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Open web view", action: open)
                    .buttonStyle(.borderedProminent)
                    .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xxxl)
        .frame(width: 460)
    }

    private func open() {
        guard let coordinator = model.canvasRegistry.coordinator(for: board.id) else {
            error = "The board is not ready yet. Try again in a moment."
            return
        }
        do {
            try coordinator.revealWebView(rawURL: urlText)
            dismiss()
        } catch {
            self.error = "Enter a valid http or https URL."
        }
    }
}

private struct PillField: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
