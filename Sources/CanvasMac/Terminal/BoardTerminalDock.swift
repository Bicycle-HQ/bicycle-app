import AppKit
import Base
import SwiftUI
import Work

enum BoardTerminalStorage {
    static let heightKey = "terminalPanelHeight"
    static let minHeight: Double = 120
    static let maxHeight: Double = 700
}

/// The board's terminal under the canvas; the panel comes back after a relaunch with the earlier output above a fresh shell.
struct BoardTerminalDock<Content: View>: View {
    let board: Board
    @ViewBuilder let content: () -> Content

    @AppStorage private var shown: Bool
    @AppStorage(BoardTerminalStorage.heightKey) private var height: Double = 260
    /// The height while the edge is dragged; written to storage on release.
    @State private var liveHeight: Double?
    @State private var dragStartHeight: Double?

    init(board: Board, @ViewBuilder content: @escaping () -> Content) {
        self.board = board
        self.content = content
        _shown = AppStorage(wrappedValue: false, BoardPaneStorage.terminalShownKey(boardID: board.id))
    }

    var body: some View {
        VStack(spacing: 0) {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if shown && !board.cwd.isEmpty {
                BoardTerminalPanel(boardID: board.id, folder: board.cwd, hide: { shown = false })
                    .id(board.id)
                    .frame(height: liveHeight ?? height)
                    .overlay(alignment: .top) { resizeHandle }
                    .transition(.move(edge: .bottom))
            }
        }
        .animation(.easeOut(duration: Motion.base), value: shown)
    }

    private var resizeHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(height: 8)
            .contentShape(Rectangle())
            .offset(y: -4)
            .pointerStyle(.rowResize)
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartHeight ?? height
                        if dragStartHeight == nil { dragStartHeight = height }
                        liveHeight = min(BoardTerminalStorage.maxHeight,
                                         max(BoardTerminalStorage.minHeight, start - value.translation.height))
                    }
                    .onEnded { _ in
                        if let liveHeight { height = liveHeight }
                        liveHeight = nil
                        dragStartHeight = nil
                    }
            )
            .accessibilityHidden(true)
    }
}

/// The board's terminal tabs; every tab's shell runs while on screen, and leaving the board, hiding or quitting saves their text and stops them.
private struct BoardTerminalPanel: View {
    let boardID: UUID
    let folder: String
    let hide: () -> Void
    @State private var terminals: [BoardTerminal] = []
    @State private var selected: TerminalTab?

    private var current: BoardTerminal? {
        terminals.first { $0.tab == selected } ?? terminals.first
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.md) {
                Image(systemName: "terminal")
                ForEach(Array(terminals.enumerated()), id: \.element.tab) { index, terminal in
                    Button("\(index + 1)") { selected = terminal.tab }
                        .buttonStyle(.borderless)
                        .fontWeight(terminal === current ? .semibold : .regular)
                        .foregroundStyle(terminal === current ? .primary : .secondary)
                }
                Button(action: addTab) { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .help("Open another terminal tab")
                Text((folder as NSString).abbreviatingWithTildeInPath)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .foregroundStyle(.secondary)
                Spacer()
                Button { current.map(removeTab) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help("Remove this tab and its saved output")
                Button(action: hide) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Hide the terminal; its output stays for next time")
            }
            .font(Typography.label)
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.sm)
            Divider()
            if let current {
                TerminalHost(view: current.view).id(current.tab)
            } else {
                Spacer()
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear {
            terminals = BoardTerminalSnapshot.tabs(boardID).map(open)
        }
        .onDisappear { terminals.forEach(BoardTerminals.shared.close) }
    }

    private func addTab() {
        let tab = TerminalTab(boardID: boardID, id: UUID())
        terminals.append(open(tab))
        selected = tab
        saveTabs()
    }

    /// Starts the tab's shell; a shell that exits by itself removes its tab.
    private func open(_ tab: TerminalTab) -> BoardTerminal {
        let terminal = BoardTerminals.shared.open(tab, folder: folder)
        terminal.onExit = { [weak terminal] in terminal.map(removeTab) }
        return terminal
    }

    /// Removes the tab; removing the last one hides the panel.
    private func removeTab(_ terminal: BoardTerminal) {
        BoardTerminals.shared.remove(terminal.tab)
        terminals.removeAll { $0 === terminal }
        selected = terminals.last?.tab
        saveTabs()
        if terminals.isEmpty { hide() }
    }

    private func saveTabs() {
        BoardTerminalSnapshot.saveTabs(terminals.map(\.tab), boardID)
    }
}

/// Hosts the board's terminal view in the panel.
private struct TerminalHost: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView {
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
