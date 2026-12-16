import AppKit
import AssemblyCore
import Base
import Stage
import Work
import SwiftUI

/// The glass sidebar. `board` and `canvas` are nil when no board is open.
struct BoardRail: View {
    let board: Board?
    let canvas: BaseCanvasModel?
    var docked = false

    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openSettings) private var openSettings
    @State private var showingNewBoard = false
    // One global key per section, not per board.
    @AppStorage("sidebar.onThisBoard.open") private var islandsOpen = false
    @AppStorage("sidebar.boards.open") private var boardsOpen = true
    @AppStorage("sidebar.boards.archivedOpen") private var archivedOpen = false
    /// One folder key per line.
    @AppStorage("sidebar.folders.collapsed") private var collapsedFolders = ""
    /// One "id<TAB>seconds-since-1970" a line.
    @AppStorage("sidebar.folders.hidden") private var hiddenFolders = ""

    static let width: CGFloat = 252

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xxl + Space.xs) {
                    newBoard
                    needsAttention
                    boards
                }
                .padding(.vertical, Space.xxl)
                .padding(.horizontal, Space.md)
            }
            .scrollIndicators(.hidden)
            // Rows scrolled up stop at the rail's top edge instead of
            // running under the traffic lights and the toggle.
            .clipShape(Rectangle())

            footer
        }
        .frame(width: Self.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .foregroundStyle(Glass.ink(scheme))
        .padding(.top, docked ? 28 : 0)
        .glassPanel(UnevenRoundedRectangle(
            topLeadingRadius: docked ? 0 : Glass.islandRadius,
            bottomLeadingRadius: docked ? 0 : Glass.islandRadius,
            bottomTrailingRadius: docked ? 0 : Glass.islandRadius,
            topTrailingRadius: docked ? 0 : Glass.islandRadius,
            style: .continuous))
        .sheet(isPresented: $showingNewBoard) { NewBoardSheet() }
    }

    // MARK: - On this board

    /// A retired type draws nothing on the canvas, so it is not listed either.
    private var islands: [CanvasObject] {
        guard let canvas else { return [] }
        return canvas.islands.filter { object in
            object.kind == .island && !entry(for: object).retired
        }
    }

    private func entry(for object: CanvasObject) -> NativeIslandCatalog.Entry {
        NativeIslandCatalog.entry(for: object.island?.islandType ?? NativeIslandCatalog.excalidraw.type)
    }

    private var onThisBoard: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            SectionHeading(title: "On this board", open: $islandsOpen,
                           showLabel: "Show islands on this board",
                           hideLabel: "Hide islands on this board")
            if islandsOpen {
                ForEach(islands) { object in
                    RailItem(isCurrent: canvas?.selectedIslandID == object.id, action: { reveal(object.id) }) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Glass.accent(scheme).opacity(0.85))
                            .frame(width: 8, height: 8)
                        Text(object.label ?? entry(for: object).title)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .help("Show this island")
                }
            }
        }
    }

    /// A focused island owns the camera, so focus is released first.
    private func reveal(_ id: String) {
        guard let canvas else { return }
        if canvas.focusedIslandID != nil { canvas.unfocus("rail opened an island") }
        canvas.fit(id)
    }

    // MARK: - New board

    /// The guide tour points at this row; it makes a board as a folder's "+" does.
    private var newBoard: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            RailItem(isCurrent: false, action: { model.newBoardFromSidebar() }) {
                Image(systemName: "plus")
                    .foregroundStyle(Glass.ink2(scheme))
                    .frame(width: 16)
                Text("New board")
            }
            .help("New board in the last folder you used")
            .accessibilityLabel("New board")
            .overlay { tourRing }
            RailItem(isCurrent: false, action: { showingNewBoard = true }) {
                Image(systemName: "plus")
                    .foregroundStyle(Glass.ink2(scheme))
                    .frame(width: 16)
                Text("New folder")
            }
            .help("Start a new board in another folder")
            .accessibilityLabel("New folder")
            .overlay { tourRing }
        }
    }

    @ViewBuilder
    private var tourRing: some View {
        if model.guideTourV2.highlightsNewBoard {
            RoundedRectangle(cornerRadius: Space.xl, style: .continuous)
                .stroke(Glass.accent(scheme), lineWidth: 2)
                .allowsHitTesting(false)
        }
    }

    // MARK: - Needs attention

    /// A board listed here stays in its group too.
    @ViewBuilder
    private var needsAttention: some View {
        let entries = model.boardStatus.attention()
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Needs attention")
                    .font(Typography.label)
                    .foregroundStyle(Glass.ink3(scheme))
                    .padding(.horizontal, Space.xl)
                let assigned = entries.filter { $0.boardID != nil }
                let unassigned = entries.filter { $0.boardID == nil }
                ForEach(assigned) { AttentionRow(entry: $0) }
                if !unassigned.isEmpty {
                    Text("Unassigned")
                        .font(Typography.label)
                        .foregroundStyle(Glass.ink3(scheme))
                        .padding(.horizontal, Space.xl)
                    ForEach(unassigned) { AttentionRow(entry: $0) }
                }
            }
        }
    }

    // MARK: - Boards

    /// Listing, order and grouping are `SessionListVM`'s; this only draws it.
    private var boards: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            SectionHeading(title: "Boards", open: $boardsOpen,
                           showLabel: "Show boards", hideLabel: "Hide boards")
            if boardsOpen {
                if !sessionList(now: Date()).hasBoards {
                    Text("No boards yet. Create one to start a fresh agent.")
                        .font(Typography.label)
                        .foregroundStyle(Glass.ink3(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Space.xl)
                }
                // Once a minute, so "13m" keeps counting.
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let list = sessionList(now: context.date)
                    let byID = boardsByID
                    VStack(alignment: .leading, spacing: Space.lg) {
                        ForEach(list.groups) { folder in
                            FolderGroup(folder: folder, boards: byID,
                                        onToggle: { toggle(folder) },
                                        onRemove: { remove(folder) })
                        }
                        let archived = list.archived
                        if !archived.isEmpty {
                            VStack(alignment: .leading, spacing: Space.xxs) {
                                RailItem(isCurrent: false, action: {
                                    withAnimation(.easeOut(duration: 0.15)) { archivedOpen.toggle() }
                                }) {
                                    Image(systemName: archivedOpen ? "chevron.down" : "chevron.right")
                                        .font(Typography.label)
                                        .frame(width: 16)
                                    Text("Archived (\(archived.count))")
                                    Spacer(minLength: 0)
                                }
                                .foregroundStyle(Glass.ink3(scheme))
                                if archivedOpen {
                                    ForEach(archived) { row in
                                        if let b = byID[row.id] { RailBoardRow(board: b, row: row) }
                                    }
                                }
                            }
                            .padding(.horizontal, Space.md)
                        }
                    }
                }
            }
        }
        .task {
            await model.boardListOpened()
        }
    }

    private func sessionList(now: Date) -> SessionListVM {
        let statuses = model.boardStatus.summaries()
        return SessionListVM(sources: model.boards.map { SessionListVM.Source(board: $0, status: statuses[$0.id] ?? .idle) },
                      currentID: board?.id,
                      held: model.railHeldBoards, hidden: hiddenMap, collapsed: collapsedSet, now: now,
                      dateLabel: SessionListVM.Source.macDateLabel)
    }

    private var boardsByID: [UUID: Board] {
        Dictionary(model.boards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var collapsedSet: Set<String> {
        Set(collapsedFolders.split(separator: "\n").map(String.init))
    }

    private func toggle(_ folder: SessionListVM.Group) {
        var set = collapsedSet
        if set.contains(folder.id) { set.remove(folder.id) } else { set.insert(folder.id) }
        withAnimation(.easeOut(duration: 0.15)) {
            collapsedFolders = set.sorted().joined(separator: "\n")
        }
    }

    private var hiddenMap: [String: Date] {
        var map: [String: Date] = [:]
        for line in hiddenFolders.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2, let seconds = Double(parts[1]) else { continue }
            map[String(parts[0])] = Date(timeIntervalSince1970: seconds)
        }
        return map
    }

    private func remove(_ folder: SessionListVM.Group) {
        var map = hiddenMap
        map[folder.id] = Date()
        withAnimation(.easeOut(duration: 0.15)) {
            hiddenFolders = map.sorted { $0.key < $1.key }
                .map { "\($0.key)\t\($0.value.timeIntervalSince1970)" }
                .joined(separator: "\n")
        }
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 0) {
            RailItem(isCurrent: false, action: { BicycleDocsLink.open(from: "sidebar") }) {
                Image(systemName: "book")
                    .foregroundStyle(Glass.ink2(scheme))
                    .frame(width: 16)
                Text("Docs").foregroundStyle(Glass.ink2(scheme))
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
                    .font(Typography.labelSmall)
                    .foregroundStyle(Glass.ink3(scheme))
            }
            .help("Open the Bicycle docs in your browser")
            .accessibilityLabel("Docs")

            // Sparkle's own alert is easy to miss.
            if AppUpdater.shared.availableVersion != nil {
                UpdateCard { AppUpdater.shared.checkForUpdates() }
                    .padding(.bottom, Space.sm)
            }

            // Settings stays reachable from the window, not only from ⌘,.
            RailItem(isCurrent: false, action: { openSettings() }) {
                Image(systemName: "gearshape")
                    .foregroundStyle(Glass.ink2(scheme))
                    .frame(width: 16)
                Text("Settings").foregroundStyle(Glass.ink2(scheme))
            }
            .help("Models, voices and the rest of Bicycle's settings")
        }
        .padding(.horizontal, Space.md)
        .padding(.bottom, Space.lg)
    }
}

// MARK: - Rows

private struct UpdateCard: View {
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.md) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Update available")
                        .fontWeight(.semibold)
                        .foregroundStyle(Glass.ink(scheme))
                    Text("Install the new Bicycle")
                        .font(Typography.labelSmall)
                        .foregroundStyle(Glass.ink2(scheme))
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(Typography.labelSmall)
                    .foregroundStyle(Glass.ink3(scheme))
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(hovering ? 0.26 : 0.16),
                        in: RoundedRectangle(cornerRadius: Space.xl, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Space.xl, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help("A new version of Bicycle is ready to install")
        .accessibilityLabel("Update Bicycle")
    }
}

private struct SectionHeading: View {
    let title: String
    @Binding var open: Bool
    let showLabel: String
    let hideLabel: String

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { open.toggle() }
        } label: {
            HStack(spacing: Space.sm) {
                Text(title.uppercased())
                    .font(Typography.labelSmall.weight(.medium).monospaced())
                    .tracking(0.9)
                Image(systemName: "chevron.right")
                    .font(Typography.labelSmall.weight(.semibold))
                    .rotationEffect(.degrees(open ? 90 : 0))
            }
            .foregroundStyle(Glass.ink3(scheme))
            .padding(.horizontal, Space.xl)
            .padding(.bottom, Space.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .accessibilityLabel(open ? hideLabel : showLabel)
        .help(open ? hideLabel : showLabel)
    }
}

private struct RailItem<Label: View>: View {
    let isCurrent: Bool
    let action: () -> Void
    var help = ""
    @ViewBuilder let label: () -> Label

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.lg) {
                label()
            }
            .font(Typography.body)
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isCurrent || hovering ? Glass.chip(scheme) : .clear,
                        in: RoundedRectangle(cornerRadius: Space.xl, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
    }
}

private struct FolderGroup: View {
    let folder: SessionListVM.Group
    let boards: [UUID: Board]
    let onToggle: () -> Void
    let onRemove: () -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false
    @State private var showingAll = false
    @State private var resumingHere = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            header
                .sheet(isPresented: $resumingHere) { NewBoardSheet(folder: folder.path, resuming: true) }
            if !collapsed {
                ForEach(folder.shown(expanded: showingAll)) { row in
                    if let board = boards[row.id] { RailBoardRow(board: board, row: row) }
                }
                if folder.hasMore {
                    RailItem(isCurrent: false, action: { withAnimation(.easeOut(duration: 0.15)) { showingAll.toggle() } }) {
                        Text(showingAll ? "Less" : "More").foregroundStyle(Glass.ink3(scheme))
                    }
                }
            }
        }
    }

    private var collapsed: Bool { folder.collapsed }

    /// The add button stays in the layout so its menu is not torn down when the pointer leaves.
    private var showsAdd: Bool { !folder.path.isEmpty }

    private var header: some View {
        HStack(spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: Space.lg) {
                    Image(systemName: "folder")
                        .foregroundStyle(Glass.ink2(scheme))
                        .frame(width: 16)
                    Text(folder.name)
                        .foregroundStyle(Glass.ink2(scheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Glass.ink3(scheme))
                    Spacer(minLength: Space.sm)
                }
                .padding(.leading, Space.xl)
                .padding(.trailing, showsAdd ? 0 : Space.xl)
                .padding(.vertical, Space.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(folder.name)
            .accessibilityHint(collapsed ? "Show boards in this folder" : "Hide boards in this folder")
            if showsAdd {
                Menu {
                    Button("New Board") { model.createBoard(inFolder: folder.path) }
                    Button("Resume a Chat…") { resumingHere = true }
                } label: {
                    Image(systemName: "plus")
                        .foregroundStyle(Glass.ink2(scheme))
                } primaryAction: {
                    model.createBoard(inFolder: folder.path)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .fixedSize()
                .opacity(hovering || resumingHere ? 1 : 0)
                .help("New board in \(folder.name)")
                .accessibilityLabel("New board in \(folder.name)")
                .padding(.leading, Space.lg)
                .padding(.trailing, Space.xl)
            }
        }
        .font(Typography.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovering ? Glass.chip(scheme) : .clear,
                    in: RoundedRectangle(cornerRadius: Space.xl, style: .continuous))
        .onHover { hovering = $0 }
        .help(folder.path.isEmpty ? folder.name : folder.path)
        .accessibilityElement(children: .contain)
        .contextMenu {
            if !folder.path.isEmpty {
                Button { model.createBoard(inFolder: folder.path) } label: {
                    Label("New board here", systemImage: "plus")
                }
                Button { resumingHere = true } label: {
                    Label("Resume a chat here…", systemImage: "arrow.uturn.backward")
                }
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.path)])
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
            }
            // Not for the open board's folder (the board would vanish) or "No folder" (nothing could bring it back).
            if !folder.path.isEmpty, !folder.holdsCurrent {
                Divider()
                Button(action: onRemove) {
                    Label("Remove from Sidebar", systemImage: "eye.slash")
                }
                .help("Hides the folder until a new board is made in it; no board is deleted")
            }
        }
        .labelStyle(.titleAndIcon)
    }
}

private struct RailBoardRow: View {
    let board: Board
    let row: SessionListVM.Row

    private var isCurrent: Bool { row.isCurrent }

    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @State private var renaming = false
    @State private var draft = ""
    @State private var confirmingDelete = false
    @State private var showingSettings = false
    @State private var showingPreview = false
    @State private var showingWebView = false
    @State private var hovering = false
    @State private var titleWidth: CGFloat = 0
    @State private var fullTitleWidth: CGFloat = 0

    private var showsMenuButton: Bool { hovering || isCurrent }
    private var rowHelp: String {
        let title = fullTitleWidth > titleWidth + 0.5 ? row.title : nil
        return [title, row.status.detail].compactMap { $0 }.joined(separator: "\n")
    }

    var body: some View {
        Group {
            if renaming {
                RenameField(draft: $draft, commit: commit, cancel: { renaming = false })
                    .padding(.horizontal, Space.md)
            } else {
                RailItem(isCurrent: isCurrent, action: { model.boardStatus.open(board.id) },
                         help: rowHelp) {
                    StatusDot(summary: row.status, isCurrent: isCurrent)
                        .frame(width: 16)
                    Text(row.title).lineLimit(1)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { titleWidth = $0 }
                        // The untruncated width, so the tooltip appears only when the title is cut.
                        .background(Text(row.title).fixedSize().hidden()
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { fullTitleWidth = $0 })
                    if row.status.count > 1 {
                        Text("\(row.status.count)")
                            .font(Typography.label)
                            .monospacedDigit()
                            .foregroundStyle(StatusDot.color(row.status.status, scheme: scheme))
                    }
                    Spacer(minLength: Space.sm)
                    Text(row.ageLabel)
                        .font(Typography.label)
                        .monospacedDigit()
                        .foregroundStyle(Glass.ink3(scheme))
                        .help(row.updatedAt.formatted(date: .abbreviated, time: .shortened))
                        .opacity(showsMenuButton ? 0 : 1)
                }
                .overlay(alignment: .trailing) {
                    if showsMenuButton {
                        Menu { menuItems } label: { Image(systemName: "ellipsis") }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .padding(.trailing, Space.xl)
                            .help("Rename, open a local preview, change the base harness, or delete this board")
                            .accessibilityLabel("Board menu")
                    }
                }
                .onHover { hovering = $0 }
            }
        }
        .contextMenu { menuItems }
        .sheet(isPresented: $confirmingDelete) { DeleteBoardSheet(board: board) }
        .sheet(isPresented: $showingSettings) { BoardSettingsSheet(board: board) }
        .sheet(isPresented: $showingPreview) { PreviewEntrySheet(board: board) }
        .sheet(isPresented: $showingWebView) { WebViewEntrySheet(board: board) }
    }

    /// Preview lands on the open board's canvas, so only the open board offers it.
    private var menuItems: some View {
        BoardMenuItems(board: board,
                       onRename: { draft = board.name; renaming = true },
                       onSettings: { showingSettings = true },
                       onDelete: { confirmingDelete = true },
                       onPreview: isCurrent ? { showingPreview = true } : nil,
                       onWebView: isCurrent ? { showingWebView = true } : nil)
    }

    private func commit() {
        renaming = false
        model.manager.rename(board: board, to: draft, auto: false)
    }
}

/// macOS 15 keeps a `Label`'s icon only under `.labelStyle(.titleAndIcon)`, and `role: .destructive` sets no colour,
/// so Delete board carries its own red (an `NSImage`, since a SwiftUI `Image` would be tinted black).
struct BoardMenuItems: View {
    let board: Board
    let onRename: () -> Void
    let onSettings: () -> Void
    let onDelete: () -> Void
    var onPreview: (() -> Void)?
    var onWebView: (() -> Void)?

    @Environment(AppModel.self) private var model

    var body: some View {
        items.labelStyle(.titleAndIcon)
    }

    /// A muted board only shows in the side panel; its questions still show a banner.
    private var muteButton: some View {
        let muted = AppSettings.notificationPolicy.mutedBoards.contains(board.id)
        return Button {
            var policy = AppSettings.notificationPolicy
            policy.mutedBoards.formSymmetricDifference([board.id])
            AppSettings.setNotificationPolicy(policy)
        } label: {
            Label(muted ? "Unmute notifications" : "Mute notifications",
                  systemImage: muted ? "bell" : "bell.slash")
        }
    }

    @ViewBuilder
    private var items: some View {
        Button(action: onRename) { Label("Rename", systemImage: "pencil") }
        Button { model.duplicateBoard(board) } label: {
            Label("Duplicate", systemImage: "plus.square.on.square")
        }
        if model.canShareLink(board) {
            Button { model.shareLink(board) } label: { Label("Share link…", systemImage: "link") }
        }
        muteButton
        Divider()
        if case let .headless(agent, _) = board.target {
            Menu {
                // Built-ins only: an added agent cannot build a knowledge base.
                ForEach(HarnessRegistry.builtIn.ids, id: \.self) { id in
                    Button { model.manager.changeHarness(of: board, to: id) } label: {
                        if agent == id {
                            Label(id.displayName, systemImage: "checkmark")
                        } else {
                            Text(id.displayName)
                        }
                    }
                }
            } label: {
                Label("Base harness", systemImage: "terminal")
            }
        }
        if model.manager.kbScheduler != nil, !board.cwd.isEmpty {
            Button { model.manager.rewriteProjectOverview(boardID: board.id) } label: {
                Label("Rewrite project overview", systemImage: "arrow.clockwise")
            }
        }
        if let onPreview {
            Button(action: onPreview) { Label("Open preview", systemImage: "macwindow") }
        }
        if let onWebView {
            Button(action: onWebView) { Label("Open web view", systemImage: "globe") }
        }
        Button(action: onSettings) { Label("Board settings", systemImage: "gearshape") }
        if DebugModeFlag.shared.isOn {
            Button { AppKitSurfaces.copyToClipboard(board.id.uuidString.lowercased()) } label: {
                Label("Copy board ID", systemImage: "doc.on.doc")
            }
        }
        Button { model.setBoardArchived(!board.isArchived, board) } label: {
            Label(board.isArchived ? "Unarchive board" : "Archive board",
                  systemImage: board.isArchived ? "tray.and.arrow.up" : "archivebox")
        }
        Divider()
        // The confirmation sheet is the only undo.
        Button(role: .destructive, action: onDelete) {
            Label {
                Text("Delete board").foregroundColor(Color(nsColor: .systemRed))
            } icon: {
                Self.redTrash.map { Image(nsImage: $0) } ?? Image(systemName: "trash")
            }
        }
    }

    private static let redTrash: NSImage? = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(paletteColors: [.systemRed]))
}

struct SidebarToggleButton: View {
    @Binding var collapsed: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.18)) { collapsed.toggle() }
        } label: {
            Image(systemName: "sidebar.leading")
                .font(Typography.body)
                // With the sidebar closed the icon sits on the sky, so it goes light.
                .foregroundStyle(collapsed ? Color.white.opacity(0.85) : Glass.ink2(scheme))
                .shadow(color: collapsed ? Glass.shadow : .clear, radius: 2)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("\\", modifiers: .command)
        .help(collapsed ? "Show sidebar (⌘\\)" : "Hide sidebar (⌘\\)")
        .accessibilityLabel(collapsed ? "Show sidebar" : "Hide sidebar")
    }
}

struct BoardSidebarDock<Content: View>: View {
    let board: Board?
    let canvas: BaseCanvasModel?
    @Binding var collapsed: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 0) {
            if !collapsed {
                BoardRail(board: board, canvas: canvas, docked: true)
                    .ignoresSafeArea()
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Pan the camera opposite the rail's width so the islands stay put on screen.
        .onChange(of: collapsed) { _, nowCollapsed in
            canvas?.pan(by: BoardSize(width: nowCollapsed ? -BoardRail.width : BoardRail.width, height: 0))
        }
        .overlay(alignment: .topLeading) {
            // On the traffic lights' line, open or closed, so the toggle never moves under the pointer.
            SidebarToggleButton(collapsed: $collapsed)
                .padding(.leading, 70)
                .offset(y: -1)
                .ignoresSafeArea()
        }
    }
}

/// A board row's status mark: spinner, amber, red, accent or plain dot.
struct StatusDot: View {
    let summary: BoardRunSummary
    let isCurrent: Bool

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func color(_ status: BoardRunStatus, scheme: ColorScheme) -> Color {
        switch status {
        case .needsInput: Glass.caution(scheme)
        case .failed: Glass.danger(scheme)
        case .running, .doneUnseen: Glass.accent(scheme).opacity(0.8)
        case .idle: Glass.ink3(scheme).opacity(0.6)
        }
    }

    var body: some View {
        Group {
            switch summary.status {
            case .running where !reduceMotion:
                ProgressView().controlSize(.small).frame(width: 14, height: 14)
            case .needsInput, .failed, .running, .doneUnseen:
                Circle().fill(Self.color(summary.status, scheme: scheme)).frame(width: 8, height: 8)
            case .idle:
                Circle()
                    .fill(isCurrent ? Glass.accent(scheme).opacity(0.8) : Glass.ink3(scheme).opacity(0.6))
                    .frame(width: 6, height: 6)
            }
        }
        .accessibilityLabel("Run status")
        .accessibilityValue(summary.status == .idle ? "Idle"
                            : summary.detail?.components(separatedBy: "\n").first ?? BoardStatusModel.label(summary.status))
    }
}

private struct AttentionRow: View {
    let entry: BoardStatusModel.Attention

    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            RailItem(isCurrent: false, action: { model.boardStatus.acknowledge(entry) }) {
                StatusDot(summary: BoardRunSummary(status: entry.status, count: 1), isCurrent: false)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 0) {
                    Text(entry.title).lineLimit(1)
                    if let detail = entry.detail {
                        Text(detail)
                            .font(Typography.label)
                            .foregroundStyle(Glass.ink3(scheme))
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            .help(entry.detail ?? entry.title)
            if let actions = entry.notification?.actions, !actions.isEmpty {
                HStack(spacing: Space.xs) {
                    ForEach(actions, id: \.self) { action in
                        Button(action.title) { model.boardStatus.perform(action, on: entry) }
                            .controlSize(.small)
                    }
                }
                .padding(.leading, Space.xl + 16)
            }
        }
    }
}
