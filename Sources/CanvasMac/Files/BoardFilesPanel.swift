import AppKit
import Base
import SwiftUI

enum RevertTarget: Identifiable, Equatable {
    /// Every change; `new` of them are untracked files, which go to the Trash.
    case all(count: Int, new: Int)
    case file(String)
    /// An untracked file: reverting it moves it to the Trash.
    case newFile(String)
    case hunk(String, Int)

    var id: String {
        switch self {
        case .all: "all"
        case .file(let path), .newFile(let path): "file:\(path)"
        case .hunk(let path, let index): "hunk:\(path):\(index)"
        }
    }

    var message: String {
        switch self {
        case .all(let count, let new) where new > 0:
            "Revert all changes in \(count) \(count == 1 ? "file" : "files")? This also moves \(new) new "
                + "\(new == 1 ? "file" : "files") to the Trash; Undo does not bring those back."
        case .all(let count, _): "Revert all changes in \(count) \(count == 1 ? "file" : "files")? You can undo this right after."
        case .newFile(let path): "Delete \((path as NSString).lastPathComponent)? It is a new file git does not track, so it moves to the Trash."
        case .file(let path): "Revert changes in 1 file (\((path as NSString).lastPathComponent))?"
        case .hunk(let path, let index): "Revert hunk \(index + 1) in 1 file (\((path as NSString).lastPathComponent))?"
        }
    }

    /// Reverting a whole file: an untracked one is deleted, not restored.
    static func forFile(_ path: String, in changes: [FileChange]) -> RevertTarget {
        changes.first { $0.path == path }?.status == .untracked ? .newFile(path) : .file(path)
    }

    var title: String {
        switch self {
        case .newFile: "Delete new file"
        default: "Revert changes"
        }
    }

    var confirm: String {
        switch self {
        case .newFile: "Move to Trash"
        default: "Revert"
        }
    }
}

struct BoardFilesPanel: View {
    let board: Board
    @Bindable var files: BoardFilesModel
    let close: () -> Void

    enum Tab: String, CaseIterable { case changes = "Changes", files = "Files" }

    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var scheme
    @State private var tab: Tab = .changes
    @State private var selectedPath: String?
    @State private var scrollRequest = 0
    @State private var focusedHunk = 0
    @State private var pendingRevert: RevertTarget?
    @State private var commentRequest = 0
    @State private var showsUndo = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let error = files.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(Typography.label)
                    .foregroundStyle(Palette.danger)
                    .padding(Space.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            content
            if tab == .changes, !files.comments.isEmpty { Divider(); footer }
        }
        // The top-right buttons sit over this band; the header starts below them.
        .padding(.top, TopRightCluster.buttonTop + 46)
        // Opaque: code over the sky is hard to read.
        .background(Glass.codeSurface(scheme))
        .overlay(alignment: .leading) { Rectangle().fill(Glass.line(scheme)).frame(width: 1) }
        .overlay(alignment: .bottom) { undoToast }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(phases: .down) { handleKey($0) }
        .confirmationDialog(pendingRevert?.title ?? "Revert changes", isPresented: Binding(
            get: { pendingRevert != nil }, set: { if !$0 { pendingRevert = nil } }
        ), presenting: pendingRevert) { target in
            Button(target.confirm, role: .destructive) { perform(target) }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text(target.message)
        }
        .onChange(of: files.canUndoRevert) { _, can in withAnimation(.easeOut(duration: Motion.base)) { showsUndo = can } }
        .onAppear(perform: showReveal)
        .onChange(of: files.reveal?.id) { _, _ in showReveal() }
    }

    private func showReveal() {
        guard let reveal = files.reveal else { return }
        if reveal.path == nil {
            tab = .changes
            files.finishReveal(reveal.id)
        } else {
            tab = .files
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            HStack(spacing: Space.md) {
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                if files.isRefreshing { ProgressView().controlSize(.small) }
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Close changes panel (⇧⌘D)")
                    .accessibilityLabel("Close changes panel")
            }
            if tab == .changes, files.state != .noFolder {
                HStack(spacing: Space.md) {
                    Menu(files.scope.title) {
                        ForEach(FilesScope.allCases) { scope in
                            Button(scope.title) { files.scope = scope }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    if !files.baseLabel.isEmpty {
                        Text(files.baseLabel)
                            .font(Typography.label)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                HStack(spacing: Space.md) {
                    Text("\(files.changes.count) \(files.changes.count == 1 ? "file" : "files")")
                        .font(Typography.label)
                    TotalsText(added: files.totals.added, removed: files.totals.removed)
                    Spacer()
                    if files.scope.isWritable { bulkActions }
                }
            }
        }
        .padding(Space.xl)
    }

    private var bulkActions: some View {
        HStack(spacing: Space.xs) {
            // Each scope offers only what it can do: staging from Unstaged,
            // unstaging from Staged.
            if files.scope == .staged {
                Button("Unstage all") { Task { await files.unstage(nil) } }
            } else {
                Button("Stage all") { Task { await files.stage(nil) } }
            }
            Button("Revert all") {
                pendingRevert = .all(count: files.changes.count,
                                     new: files.changes.filter { $0.status == .untracked }.count)
            }
            .foregroundStyle(Palette.danger)
        }
        .controlSize(.small)
        .disabled(files.writesBlockedReason != nil || files.changes.isEmpty)
        .help(files.writesBlockedReason ?? "")
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if files.state == .noFolder {
            emptyState("This board has no folder", symbol: "folder.badge.questionmark")
        } else {
            switch tab {
            case .changes: changesTab
            case .files:
                if files.state == .notGit {
                    emptyState("This folder is not a git repository", symbol: "externaldrive.badge.xmark")
                } else {
                    FilesTab(board: board, files: files, showDiff: { path in
                        tab = .changes
                        select(path)
                    })
                }
            }
        }
    }

    @ViewBuilder private var changesTab: some View {
        if files.pendingChangeCount > 0 {
            Button {
                files.refresh()
            } label: {
                Text("\(files.pendingChangeCount) new \(files.pendingChangeCount == 1 ? "change" : "changes") · Refresh")
                    .font(Typography.label)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderless)
            .padding(.vertical, Space.sm)
            .background(Glass.chip(scheme))
        }
        if files.changes.isEmpty {
            emptyState("No changes in this scope", symbol: "checkmark.circle")
        } else {
            ChangesListView(changes: files.changes, selectedPath: selectedPath, select: select)
                .frame(maxHeight: 200)
            Divider()
            DiffScrollView(
                board: board, files: files, selectedPath: selectedPath, scrollRequest: scrollRequest,
                focusedHunk: focusedHunk, commentRequest: commentRequest,
                requestRevert: { pendingRevert = $0 }
            )
        }
    }

    private func emptyState(_ title: String, symbol: String) -> some View {
        VStack(spacing: Space.md) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.secondary)
            Text(title).font(Typography.body).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Text("\(files.comments.count) \(files.comments.count == 1 ? "comment" : "comments")")
                .font(Typography.label)
            Spacer()
            Button("Send to agent ⌘↵", action: sendComments)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSend)
        }
        .padding(Space.xl)
    }

    private var canSend: Bool {
        app.manager.canSendTranscriptMessage(to: app.manager.typedTurnSession(for: board))
    }

    private func sendComments() {
        guard !files.comments.isEmpty, canSend else { return }
        let text = files.reviewMessage()
        guard !text.isEmpty else { return }
        // As Chat mode sends: to the board even when its agent has exited.
        let target = app.manager.typedTurnSession(for: board)
        app.manager.sendTranscriptMessage(text, to: target)
        files.comments.removeAll()
        files.scope = .lastRun
    }

    // MARK: Undo

    @ViewBuilder private var undoToast: some View {
        if showsUndo, files.canUndoRevert {
            HStack(spacing: Space.md) {
                Text("Changes reverted").font(Typography.label)
                Button("Undo") { Task { _ = await files.undoLastRevert() } }
                    .buttonStyle(.borderless)
                Button { showsUndo = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.md)
            .background(Capsule().fill(Glass.chip(scheme)))
            .padding(.bottom, Space.xxxl * 2)
            .transition(.opacity)
        }
    }

    // MARK: Actions

    private func select(_ path: String) {
        selectedPath = path
        focusedHunk = 0
        scrollRequest += 1
    }

    private func perform(_ target: RevertTarget) {
        Task {
            switch target {
            case .all: await files.revert(nil)
            case .file(let path), .newFile(let path): await files.revert(path)
            case .hunk(let path, let index): await files.revertHunk(path, hunk: index)
            }
        }
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard tab == .changes, press.modifiers.isEmpty || press.modifiers == .shift else { return .ignored }
        let paths = files.changes.map(\.path)
        let index = selectedPath.flatMap { paths.firstIndex(of: $0) }
        let writable = files.scope.isWritable && files.writesBlockedReason == nil
        switch press.characters {
        case "j":
            guard !paths.isEmpty else { return .ignored }
            select(paths[min((index ?? -1) + 1, paths.count - 1)])
        case "k":
            guard !paths.isEmpty else { return .ignored }
            select(paths[max((index ?? 1) - 1, 0)])
        case "n":
            let count = selectedPath.flatMap { files.diffs[$0]?.hunks.count } ?? 0
            guard count > 0 else { return .ignored }
            focusedHunk = min(focusedHunk + 1, count - 1)
            scrollRequest += 1
        case "p":
            focusedHunk = max(focusedHunk - 1, 0)
            scrollRequest += 1
        case "s":
            guard writable, let path = selectedPath else { return .ignored }
            Task { await files.stage(path) }
        case "u":
            guard writable, let path = selectedPath else { return .ignored }
            Task { await files.unstage(path) }
        case "x":
            guard writable, let path = selectedPath else { return .ignored }
            pendingRevert = .forFile(path, in: files.changes)
        case "c":
            guard selectedPath != nil else { return .ignored }
            commentRequest += 1
        default:
            return .ignored
        }
        return .handled
    }
}

/// Sign glyphs, so colour is never the only signal.
struct TotalsText: View {
    let added: Int
    let removed: Int

    var body: some View {
        HStack(spacing: Space.xs) {
            Text("+\(added)").foregroundStyle(Palette.success)
            Text("−\(removed)").foregroundStyle(Palette.danger)
        }
        .font(Typography.label.monospacedDigit())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(added) added, \(removed) removed")
    }
}

private struct FilesTab: View {
    let board: Board
    let files: BoardFilesModel
    let showDiff: (String) -> Void
    @State private var openPath: String?
    @State private var highlight: ClosedRange<Int>?

    var body: some View {
        Group {
            if let openPath {
                FileContentView(board: board, files: files, path: openPath, highlight: highlight,
                                back: { self.openPath = nil; highlight = nil }, showDiff: { showDiff(openPath) })
            } else {
                FileTreeView(files: files, open: { openPath = $0; highlight = nil })
            }
        }
        .onAppear(perform: showReveal)
        .onChange(of: files.reveal?.id) { _, _ in showReveal() }
    }

    private func showReveal() {
        guard let reveal = files.reveal, let path = reveal.path else { return }
        openPath = path
        highlight = reveal.lines
        files.finishReveal(reveal.id)
    }
}

@MainActor
enum FileActions {
    static func absolute(_ path: String, folder: String?) -> String {
        guard let folder else { return path }
        return (folder as NSString).appendingPathComponent(path)
    }

    static func openInEditor(_ path: String, board: Board, app: AppModel, folder: String?) {
        guard let folder else { return }
        let absolute = absolute(path, folder: folder)
        Task { _ = await app.evidenceOpener.openCodeFromSidePanel(boardID: board.id, path: absolute, cwd: folder) }
    }

    static func reveal(_ path: String, folder: String?) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: absolute(path, folder: folder))])
    }

    static func copy(_ path: String, folder: String?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(absolute(path, folder: folder), forType: .string)
    }
}
