import AppKit
import Base
import Work

extension AppModel {
    func wireWisprMode() {
        voice.wisprMode = wisprMode.isEnabled
        wisprMode.onEnabledChanged = { [weak self] enabled in
            self?.voice.wisprMode = enabled
        }
        wisprMode.onKeyDown = { [weak self] in self?.wisprKeyDown() }
        wisprMode.onKeyUp = { [weak self] in self?.wisprKeyUp() }
    }

    /// Only while Bicycle is in front; dictating into another app leaves Bicycle alone.
    private func wisprKeyDown() {
        guard NSApp.isActive else { return }
        let replying = voice.isReplying
        WisprLog.line("key down hearing, cuts reply=\(replying)")
        Task { await voice.dictationStarted() }
    }

    /// Wispr pastes a moment after key-up; no words by then means nothing was said.
    private func wisprKeyUp() {
        guard NSApp.isActive else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, !self.wisprMode.isDictating else { return }
            if self.voice.conversation.state == .hearing("") {
                WisprLog.line("key up, no words: back to listening")
                self.voice.dictationAbandoned()
            }
        }
    }

    /// With Talk off, Talk starts on this board first; if it cannot, the typed-turn lane answers.
    func takeDictatedTurn(_ text: String, from appName: String, boardID: UUID) {
        guard let board = manager.boards.first(where: { $0.id == boardID }) else { return }
        let talking = isTalking(boardID: boardID)
        WisprLog.line("turn app=\(appName) board=\(String(boardID.uuidString.prefix(8))) "
                   + "chars=\(text.count) talk=\(talking ? "on" : "off")")
        if talking {
            // A reply in progress is cut as a barge-in. Without Accessibility the key is not seen, so this is the first signal.
            WisprLog.line("turn cuts reply=\(voice.isReplying) state=\(voice.conversation.state)")
            Task {
                await voice.dictatedTurnArriving()
                await sendUserTurn(text, context: nil)
            }
            return
        }
        let typed = { [weak self] in
            guard let self else { return }
            self.manager.sendTranscriptMessage(text, to: self.manager.typedTurnSession(for: board))
        }
        // A conversation live or starting elsewhere is not ended for this.
        guard voice.conversation.status == .idle || voice.conversation.status == .failed,
              let session = manager.session(for: board),
              manager.contextState(for: boardID).hotkeyMayToggle(conversationLive: false) else {
            WisprLog.line("talk not started — typed turn instead")
            typed()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.toggleConversation(session: session, repoPath: board.cwd)
            if self.isTalking(boardID: boardID) {
                await self.voice.dictatedTurnArriving()
                await self.sendUserTurn(text, context: nil)
            } else {
                WisprLog.line("talk did not start — typed turn instead")
                typed()
            }
        }
    }
}
