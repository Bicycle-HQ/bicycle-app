import AppKit
import Foundation
import Runtime
import SwiftTerm

/// One terminal tab of a board; the board's first tab shares the board's id.
struct TerminalTab: Hashable {
    let boardID: UUID
    let id: UUID
}

/// A board's saved terminal tabs and their text: written when a shell stops, shown above the next shell.
enum BoardTerminalSnapshot {
    private static func directory(_ boardID: UUID) -> URL {
        SupportDirectories.boardsDirectory.appendingPathComponent(boardID.uuidString, isDirectory: true)
    }

    private static func url(_ tab: TerminalTab) -> URL {
        directory(tab.boardID).appendingPathComponent(
            tab.id == tab.boardID ? "terminal.txt" : "terminal-\(tab.id.uuidString).txt")
    }

    private static func tabsURL(_ boardID: UUID) -> URL {
        directory(boardID).appendingPathComponent("terminal-tabs.json")
    }

    /// The board's tabs in order; a board with none has its first tab.
    static func tabs(_ boardID: UUID) -> [TerminalTab] {
        let ids = (try? Data(contentsOf: tabsURL(boardID)))
            .flatMap { try? JSONDecoder().decode([UUID].self, from: $0) } ?? []
        return (ids.isEmpty ? [boardID] : ids).map { TerminalTab(boardID: boardID, id: $0) }
    }

    static func saveTabs(_ tabs: [TerminalTab], _ boardID: UUID) {
        write(try? JSONEncoder().encode(tabs.map(\.id)), to: tabsURL(boardID))
    }

    static func load(_ tab: TerminalTab) -> String? {
        try? String(contentsOf: url(tab), encoding: .utf8)
    }

    static func save(_ text: String, _ tab: TerminalTab) {
        write(text.data(using: .utf8), to: url(tab))
    }

    static func delete(_ tab: TerminalTab) {
        try? FileManager.default.removeItem(at: url(tab))
    }

    static func deleteAll(_ boardID: UUID) {
        tabs(boardID).forEach(delete)
        try? FileManager.default.removeItem(at: tabsURL(boardID))
    }

    private static func write(_ data: Data?, to file: URL) {
        guard let data else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

/// One tab's live login shell, opened under the tab's saved text.
@MainActor @Observable
final class BoardTerminal {
    let tab: TerminalTab
    let folder: String
    private(set) var running = false
    /// Called when the shell ends by itself, as after `exit`.
    var onExit: (() -> Void)?
    let view: LocalProcessTerminalView

    init(tab: TerminalTab, folder: String) {
        self.tab = tab
        self.folder = folder
        view = BoardTerminalView(frame: .zero)
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.getTerminal().setCursorStyle(.steadyBlock)
        view.changeScrollback(10_000)
        view.processDelegate = self
        if let snapshot = BoardTerminalSnapshot.load(tab), !snapshot.isEmpty {
            view.feed(text: snapshot.replacingOccurrences(of: "\n", with: "\r\n")
                + "\r\n\u{1b}[2m── earlier output; that shell was stopped ──\u{1b}[0m\r\n\r\n")
        }
    }

    func start() {
        guard !running else { return }
        running = true
        let env = ProcessInfo.processInfo.environment
        let shell = env["SHELL"] ?? "/bin/zsh"
        view.startProcess(executable: shell,
                          args: ["-l"],
                          environment: Terminal.getEnvironmentVariables(termName: "xterm-256color") + [
                              "SHELL=\(shell)",
                              "PATH=\(env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")",
                          ],
                          currentDirectory: folder)
    }

    /// The main screen's text, so a full-screen program open at the time does not hide the history.
    var text: String {
        String(decoding: view.getTerminal().getBufferAsData(kind: .normal), as: UTF8.self)
            .trimmingCharacters(in: .newlines)
    }

    func stop() {
        if running { view.terminate() }
        running = false
    }
}

extension BoardTerminal: @preconcurrency LocalProcessTerminalViewDelegate {
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard running else { return }
        running = false
        onExit?()
    }
}

/// The one owner of every tab's shell: a shell runs only while its board's terminal panel is on screen.
@MainActor
final class BoardTerminals {
    static let shared = BoardTerminals()
    private var shells: [TerminalTab: BoardTerminal] = [:]

    /// Starts a fresh shell under the tab's saved text.
    func open(_ tab: TerminalTab, folder: String) -> BoardTerminal {
        close(tab)
        let terminal = BoardTerminal(tab: tab, folder: folder)
        shells[tab] = terminal
        terminal.start()
        return terminal
    }

    /// Saves what the terminal shows and stops its shell; a panel that is already replaced does nothing.
    func close(_ terminal: BoardTerminal) {
        guard shells[terminal.tab] === terminal else { return }
        close(terminal.tab)
    }

    func closeAll() {
        Array(shells.keys).forEach(close)
    }

    /// Stops the tab's shell and deletes its saved text.
    func remove(_ tab: TerminalTab) {
        shells.removeValue(forKey: tab)?.stop()
        BoardTerminalSnapshot.delete(tab)
    }

    /// Stops every shell of the board and deletes its tabs.
    func remove(boardID: UUID) {
        BoardTerminalSnapshot.tabs(boardID).forEach(remove)
        BoardTerminalSnapshot.deleteAll(boardID)
    }

    private func close(_ tab: TerminalTab) {
        guard let terminal = shells.removeValue(forKey: tab) else { return }
        BoardTerminalSnapshot.save(terminal.text, tab)
        terminal.stop()
    }
}

/// Terminal view that takes its colors from its window's light or dark look.
private final class BoardTerminalView: LocalProcessTerminalView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    /// Fixed colors from this view's look: the caret layer would resolve system colors under the app's look instead.
    private func applyAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            nativeForegroundColor = NSColor.textColor.usingColorSpace(.sRGB) ?? .black
            nativeBackgroundColor = NSColor.textBackgroundColor.usingColorSpace(.sRGB) ?? .white
        }
    }
}
