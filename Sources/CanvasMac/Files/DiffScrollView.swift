import Base
import SwiftUI

struct DiffScrollView: View {
    @Environment(\.filesPanelWidth) private var panelWidth
    let board: Board
    @Bindable var files: BoardFilesModel
    let selectedPath: String?
    let scrollRequest: Int
    let focusedHunk: Int
    let commentRequest: Int
    let requestRevert: (RevertTarget) -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var scheme
    @State private var collapsed: Set<String> = []
    /// Canvas and agent files start folded; these are the ones opened.
    @State private var openedTooling: Set<String> = []
    @State private var shownLarge: Set<String> = []
    @State private var expandedRuns: Set<String> = []
    @State private var hoveredLine: String?
    @State private var editing: CommentAnchor?
    @State private var draft = ""

    static let lineHeight: CGFloat = 18
    static let foldThreshold = 6
    static let foldKeep = 3

    struct CommentAnchor: Equatable {
        var path: String
        var line: DiffLine
    }

    private var writable: Bool { files.scope.isWritable && files.writesBlockedReason == nil }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    ForEach(ordered) { change in
                        Section {
                            if !isCollapsed(change) { fileBody(change) }
                        } header: {
                            fileHeader(change)
                        }
                        .id(change.path)
                        .onAppear { files.loadDiff(change.path) }
                    }
                }
            }
            .onChange(of: scrollRequest) { _, _ in
                guard let path = selectedPath else { return }
                files.loadDiff(path)
                let hunkID = "\(path)#\(focusedHunk)"
                withAnimation(.easeOut(duration: Motion.base)) {
                    if focusedHunk > 0, files.diffs[path] != nil {
                        proxy.scrollTo(hunkID, anchor: .top)
                    } else {
                        proxy.scrollTo(path, anchor: .top)
                    }
                }
            }
            .onChange(of: commentRequest) { _, _ in
                guard let path = selectedPath,
                      let hunks = files.diffs[path]?.hunks, hunks.indices.contains(focusedHunk),
                      let line = hunks[focusedHunk].lines.first(where: { $0.kind != .context }) ?? hunks[focusedHunk].lines.first
                else { return }
                draft = ""
                editing = CommentAnchor(path: path, line: line)
            }
        }
    }

    /// The list's order: project files, then generated ones, then Canvas
    /// and agent files.
    private var ordered: [FileChange] {
        let rank: (FileChange) -> Int = { $0.isTooling ? 2 : $0.isGenerated ? 1 : 0 }
        return files.changes.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    private func isCollapsed(_ change: FileChange) -> Bool {
        change.isTooling ? !openedTooling.contains(change.path) : collapsed.contains(change.path)
    }

    private func toggle(_ change: FileChange) {
        if change.isTooling {
            if openedTooling.contains(change.path) { openedTooling.remove(change.path) } else { openedTooling.insert(change.path) }
        } else if collapsed.contains(change.path) {
            collapsed.remove(change.path)
        } else {
            collapsed.insert(change.path)
        }
    }

    // MARK: File header

    private func fileHeader(_ change: FileChange) -> some View {
        HStack(spacing: Space.md) {
            Image(systemName: isCollapsed(change) ? "chevron.right" : "chevron.down")
                .font(Typography.labelSmall)
                .foregroundStyle(.secondary)
            Text(change.status.letter)
                .font(Typography.code.weight(.semibold))
                .foregroundStyle(change.status.color)
            Button {
                FileActions.openInEditor(change.path, board: board, app: app, folder: files.folder)
            } label: {
                Text(change.path).font(Typography.label.weight(.semibold)).lineLimit(1).truncationMode(.head)
            }
            .buttonStyle(.plain)
            .help("Open in editor")
            Spacer(minLength: Space.xs)
            TotalsText(added: change.added, removed: change.removed)
            if files.scope.isWritable { fileActions(change) }
            Menu {
                Button("Open in editor") { FileActions.openInEditor(change.path, board: board, app: app, folder: files.folder) }
                Button("Show on canvas") { Task { _ = await app.openChangeDiff(boardID: board.id) } }
                Button("Reveal in Finder") { FileActions.reveal(change.path, folder: files.folder) }
                Button("Copy path") { FileActions.copy(change.path, folder: files.folder) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More actions for \(change.name)")
        }
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.sm)
        // Opaque: code scrolls under the pinned header.
        .background(Glass.codeHeader(scheme))
        .overlay(alignment: .bottom) { Rectangle().fill(Glass.line(scheme)).frame(height: 1) }
        .contentShape(Rectangle())
        .onTapGesture { toggle(change) }
    }

    private func fileActions(_ change: FileChange) -> some View {
        HStack(spacing: Space.xs) {
            if files.scope == .staged {
                iconButton("minus.circle", help: "Unstage file") { Task { await files.unstage(change.path) } }
            } else {
                iconButton("plus.circle", help: "Stage file") { Task { await files.stage(change.path) } }
            }
            if change.status == .untracked {
                // Reverting a new file deletes it: say so, in red.
                iconButton("trash", help: "Delete file") { requestRevert(.newFile(change.path)) }
                    .foregroundStyle(Palette.danger)
            } else {
                iconButton("arrow.uturn.backward", help: "Revert file") { requestRevert(.file(change.path)) }
            }
        }
        .disabled(!writable)
        .help(files.writesBlockedReason ?? "")
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.borderless)
            .help(help)
            .accessibilityLabel(help)
    }

    // MARK: File body

    @ViewBuilder private func fileBody(_ change: FileChange) -> some View {
        if let diff = files.diffs[change.path] {
            if diff.isBinary {
                note("Binary file changed")
            } else if diff.isLarge, !shownLarge.contains(change.path) {
                Button("Large diff – show") { shownLarge.insert(change.path) }
                    .buttonStyle(.link)
                    .padding(Space.xl)
            } else {
                let gutters = Gutters(diff.hunks)
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(diff.hunks.enumerated()), id: \.element.id) { index, hunk in
                            hunkView(change.path, hunk: hunk, index: index, of: diff.hunks.count, gutters: gutters,
                                     isNew: change.status == .untracked)
                        }
                    }
                    // At least the panel's width, so line and hunk bands span it.
                    .frame(minWidth: panelWidth, alignment: .leading)
                }
                .scrollIndicators(.automatic)
            }
        } else {
            ProgressView().controlSize(.small).padding(Space.xl)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(Typography.label).foregroundStyle(.secondary).padding(Space.xl)
    }

    private func hunkView(_ path: String, hunk: DiffHunkView, index: Int, of count: Int, gutters: Gutters,
                          isNew: Bool) -> some View {
        let added = hunk.lines.filter { $0.kind == .added }.count
        let removed = hunk.lines.filter { $0.kind == .removed }.count
        let end = hunk.newStart + max(hunk.newCount - 1, 0)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.md) {
                Text(hunk.header)
                    .font(Typography.code)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                // A new, untracked file is staged or deleted whole, from its
                // header; git cannot apply one hunk of it.
                if files.scope.isWritable, !isNew {
                    Group {
                        if files.scope == .staged {
                            Button("Unstage hunk") { Task { await files.unstageHunk(path, hunk: index) } }
                        } else {
                            Button("Stage hunk") { Task { await files.stageHunk(path, hunk: index) } }
                        }
                        Button("Revert hunk") { requestRevert(.hunk(path, index)) }
                    }
                    .buttonStyle(.link)
                    .font(Typography.label)
                    .disabled(!writable)
                    .help(files.writesBlockedReason ?? "")
                }
            }
            .padding(.horizontal, Space.md)
            .frame(height: Self.lineHeight + Space.sm, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.08))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Hunk \(index + 1) of \(count), lines \(hunk.newStart)–\(end), \(added) added \(removed) removed")
            .id("\(path)#\(index)")
            ForEach(segments(path, hunk: hunk, index: index), id: \.id) { segment in
                switch segment.kind {
                case .line(let line): lineRow(path, line: line, gutters: gutters)
                case .fold(let key, let hidden):
                    Button("⋯ \(hidden) unchanged lines") { expandedRuns.insert(key) }
                        .buttonStyle(.plain)
                        .font(Typography.code)
                        .foregroundStyle(.secondary)
                        .padding(.leading, gutters.codeLeading)
                        .frame(height: Self.lineHeight)
                }
            }
        }
    }

    // MARK: Folding

    private struct Segment {
        enum Kind { case line(DiffLine), fold(key: String, hidden: Int) }
        var id: String
        var kind: Kind
    }

    /// Context runs longer than `foldThreshold` show `foldKeep` lines and an expander.
    private func segments(_ path: String, hunk: DiffHunkView, index: Int) -> [Segment] {
        var out: [Segment] = []
        var run: [DiffLine] = []
        func flush() {
            let key = "\(path)#\(index)#\(run.first?.id ?? -1)"
            if run.count > Self.foldThreshold, !expandedRuns.contains(key) {
                out += run.prefix(Self.foldKeep).map { Segment(id: "l\($0.id)", kind: .line($0)) }
                out.append(Segment(id: "f\(key)", kind: .fold(key: key, hidden: run.count - Self.foldKeep)))
            } else {
                out += run.map { Segment(id: "l\($0.id)", kind: .line($0)) }
            }
            run.removeAll()
        }
        for line in hunk.lines {
            if line.kind == .context { run.append(line) } else {
                flush()
                out.append(Segment(id: "l\(line.id)", kind: .line(line)))
            }
        }
        flush()
        return out
    }

    // MARK: Lines

    /// Number columns as wide as the file's largest line number; none for a side with no lines.
    struct Gutters {
        static let commentWidth: CGFloat = 16
        static let glyphWidth: CGFloat = 14
        static let digitWidth: CGFloat = 7.6 // Typography.code, 12.5 pt monospaced
        static let gap: CGFloat = 6
        var old: CGFloat?
        var new: CGFloat?

        init(_ hunks: [DiffHunkView]) {
            let lines = hunks.flatMap(\.lines)
            old = Self.width(lines.compactMap(\.oldNumber).max())
            new = Self.width(lines.compactMap(\.newNumber).max())
        }

        private static func width(_ largest: Int?) -> CGFloat? {
            largest.map { CGFloat(String($0).count) * digitWidth }
        }

        var codeLeading: CGFloat {
            Self.commentWidth + [old, new].compactMap { $0.map { $0 + Self.gap } }.reduce(0, +) + Self.glyphWidth
        }
    }

    @ViewBuilder private func lineRow(_ path: String, line: DiffLine, gutters: Gutters) -> some View {
        let key = "\(path)#\(line.id)"
        HStack(spacing: 0) {
            Group {
                if hoveredLine == key {
                    Button {
                        draft = ""
                        editing = CommentAnchor(path: path, line: line)
                    } label: {
                        Image(systemName: "plus.square.fill").foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("Add a comment")
                    .accessibilityLabel("Add a comment on this line")
                } else {
                    Color.clear
                }
            }
            .frame(width: Gutters.commentWidth)
            if let width = gutters.old { gutter(line.oldNumber, width: width) }
            if let width = gutters.new { gutter(line.newNumber, width: width) }
            Text(glyph(line.kind))
                .frame(width: Gutters.glyphWidth)
                .foregroundStyle(lineInk(line.kind))
            Text(line.text.isEmpty ? " " : line.text)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, Space.xl)
        }
        .font(Typography.code)
        .frame(height: Self.lineHeight, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(lineBackground(line.kind))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hoveredLine = key } else if hoveredLine == key { hoveredLine = nil }
        }
        ForEach(files.comments.filter { $0.path == path && $0.line == commentLine(line) && $0.isOldSide == (line.kind == .removed) }) { comment in
            commentCard(comment)
        }
        if editing == CommentAnchor(path: path, line: line) {
            editor(path, line: line)
        }
    }

    private func gutter(_ number: Int?, width: CGFloat) -> some View {
        Text(number.map(String.init) ?? "")
            .foregroundStyle(.tertiary)
            .frame(width: width, alignment: .trailing)
            .padding(.trailing, Gutters.gap)
    }

    private func glyph(_ kind: DiffLineKind) -> String {
        switch kind {
        case .added: "+"
        case .removed: "−"
        case .context: " "
        case .noNewline: "\\"
        }
    }

    private func lineInk(_ kind: DiffLineKind) -> Color {
        switch kind {
        case .added: Palette.success
        case .removed: Palette.danger
        default: .secondary
        }
    }

    private func lineBackground(_ kind: DiffLineKind) -> Color {
        switch kind {
        case .added: Palette.success.opacity(0.14)
        case .removed: Palette.danger.opacity(0.14)
        default: .clear
        }
    }

    private func commentLine(_ line: DiffLine) -> Int {
        (line.kind == .removed ? line.oldNumber : line.newNumber) ?? line.oldNumber ?? 0
    }

    // MARK: Comments

    private func commentCard(_ comment: ReviewComment) -> some View {
        HStack(alignment: .top, spacing: Space.md) {
            Image(systemName: "text.bubble").foregroundStyle(.secondary)
            Text(comment.text).font(Typography.body).fixedSize(horizontal: false, vertical: true)
            if comment.isStale { Text("Outdated").font(Typography.labelSmall).foregroundStyle(Palette.warning) }
            Spacer(minLength: Space.md)
            Button {
                files.comments.removeAll { $0.id == comment.id }
            } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete comment")
        }
        .padding(Space.md)
        .frame(width: 280, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.sm).fill(Glass.chip(scheme)))
        .padding(.leading, Space.xxxl * 3)
        .padding(.vertical, Space.xs)
    }

    private func editor(_ path: String, line: DiffLine) -> some View {
        VStack(alignment: .leading, spacing: Space.md) {
            TextField("Comment for the agent", text: $draft, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...6)
                .onSubmit { saveComment(path, line: line) }
            HStack {
                Spacer()
                Button("Cancel") { editing = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Comment") { saveComment(path, line: line) }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
        }
        .padding(Space.md)
        .frame(width: 280)
        .background(RoundedRectangle(cornerRadius: Radius.sm).fill(Glass.chip(scheme)))
        .padding(.leading, Space.xxxl * 3)
        .padding(.vertical, Space.xs)
    }

    private func saveComment(_ path: String, line: DiffLine) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        files.comments.append(ReviewComment(
            path: path, line: commentLine(line), isOldSide: line.kind == .removed,
            excerpt: glyph(line.kind) + line.text, text: text
        ))
        editing = nil
        draft = ""
    }
}
