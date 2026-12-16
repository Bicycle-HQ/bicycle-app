import Base
import Work
import SwiftUI

/// The board's typed-turn composer, styled as the web's: the whole chat above a glass pill with a round send button.
struct TypedTurnEntry: View {
    let board: Board
    var islandLinks: IslandLinks? = nil

    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool
    @State private var historyHeight: CGFloat = 0
    @AppStorage("typedChatMaximized") private var maximized = false

    /// Half the screen tall, or maximized all of it but room for the toolbar, input and mic row; the rest scrolls.
    private var maxHistory: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 900
        return max(120, maximized ? screen - 360 : screen * 0.5 - 90)
    }

    /// A typed turn goes to the board even when its agent has exited.
    private var target: AgentSession { model.manager.typedTurnSession(for: board) }
    private var canSend: Bool { model.manager.canSendTranscriptMessage(to: target) }
    private var text: String {
        get { model.drafts[board.id].text }
        nonmutating set { model.drafts[board.id].text = newValue }
    }
    private var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var note: (text: String, danger: Bool)? {
        if !canSend { return ("Set up a voice model to send typed messages.", false) }
        return model.voice.typedTurnFailure(for: model.manager.conversationScope(for: target)).map { ($0, true) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            history
            HStack(alignment: .bottom, spacing: Space.md) {
                TextField("Ask Bicycle anything…", text: model.drafts.text(board.id), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .lineLimit(1...6)
                    .focused($focused)
                    .onKeyPress(.return, phases: .down, action: newLineOnShift)
                    .onSubmit(send)
                    .padding(.vertical, Space.md)
                    .padding(.leading, Space.lg)
                sendButton
            }
            .padding(Space.sm)
            .background(.regularMaterial, in: pill)
            .overlay(pill.strokeBorder(focused ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.1)))
            .shadow(color: focused ? Color.accentColor.opacity(0.14) : .clear, radius: 4)
            .shadow(color: .black.opacity(0.25), radius: 24, y: 12)
            .animation(.easeOut(duration: Motion.fast), value: focused)
            if let note {
                Text(note.text).font(Typography.label)
                    .foregroundStyle(note.danger ? AnyShapeStyle(Palette.danger) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.lg)
            }
        }
        .frame(maxWidth: maximized ? 1000 : 560)
        .padding(.horizontal, maximized ? Space.xxxl : 0)
        .animation(.easeOut(duration: Motion.fast), value: maximized)
        .onExitCommand(perform: maximized ? { maximized = false } : nil)
        // Deferred: focus set while the field is still joining the window is dropped.
        .onAppear { DispatchQueue.main.async { focused = true } }
        // Not cancellable: warming ends the last board's session, which waits for its reply to be written.
        .onChange(of: model.manager.conversationScope(for: target), initial: true) {
            let target = target
            Task { await model.voice.warmTypedTurns(session: target, repoPath: target.cwd) }
        }
    }

    /// Grows with its rows up to the cap, then scrolls; opens on the newest.
    private var history: some View {
        ScrollView {
            TranscriptView(scope: model.manager.conversationScope(for: target), islandLinks: islandLinks,
                           showsEmptyState: false)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { historyHeight = $0 }
                .padding(Space.md)
        }
        .defaultScrollAnchor(.bottom)
        .frame(height: historyHeight > 0 ? min(historyHeight + 2 * Space.md, maxHistory) : 0)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Radius.island, style: .continuous))
        .overlay(alignment: .topTrailing) { if historyHeight > 0 { maximizeButton } }
        .opacity(historyHeight > 0 ? 1 : 0)
    }

    private var maximizeButton: some View {
        let label = maximized ? "Restore chat" : "Maximize chat"
        return Button { maximized.toggle() } label: {
            Image(systemName: maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Radius.sm, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(Space.md)
        .help(label)
        .accessibilityLabel(label)
    }

    /// The web composer's 22 pt corner: a capsule at one line that stays rounded as the text grows.
    private var pill: RoundedRectangle { RoundedRectangle(cornerRadius: 22, style: .continuous) }

    private var sendButton: some View {
        Button(action: send) {
            Image(systemName: "arrow.up")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Palette.onAccent)
                .frame(width: 32, height: 32)
                .background(Color.accentColor, in: Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!canSend || !hasText)
        .opacity(canSend && hasText ? 1 : 0.5)
        .help("Send")
        .accessibilityLabel("Send")
    }

    /// Shift-Return breaks the line at the cursor; plain Return still sends.
    private func newLineOnShift(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.contains(.shift) else { return .ignored }
        NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil)
        return .handled
    }

    private func send() {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, canSend else { return }
        model.manager.sendTranscriptMessage(message, to: target)
        text = ""
    }
}
