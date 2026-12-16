import Base
import Stage
import Foundation

extension AppModel {
    // With no caret in a text block the hotkey does nothing.
    func dictationTarget() -> (address: Address, atCaret: Bool)? {
        guard let board = selectedBoard,
              let coordinator = canvasRegistry.coordinator(for: board.id),
              let caret = coordinator.editableCaret, let part = caret.part,
              let block = coordinator.editableDocument(caret.surface)?.block(part),
              block.kind != .heading, block.kind != .image else { return nil }
        return (caret, true)
    }

    func stopConversationForDictation() async {
        await voice.stopConversation(reason: "dictation")
    }

    func dictate(_ text: String, into address: Address, atCaret: Bool) {
        guard let boardID = selectedBoard?.id,
              let staging = stagingFactory.planStaging(for: boardID) as? AppPlanStaging else { return }
        Task {
            await staging.dictate(address: address, words: text, atCaret: atCaret)
        }
    }

    func setDictationStrip(_ text: String?, on address: Address?) {
        guard let address else { return }
        for board in manager.boards {
            guard let coordinator = canvasRegistry.coordinator(for: board.id),
                  let document = coordinator.editableDocument(address.surface) else { continue }
            let blockIndex = document.blocks.firstIndex { $0.id == address.part }
            let section = blockIndex.flatMap { index in
                document.blocks[...index].last { $0.kind == .heading }?.markdown
                    .drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
            } ?? document.title
            let label = text.map { "\($0): \(section)" } ?? (voice.conversation.status == .live ? "Voice goes into: \(section)" : nil)
            coordinator.hosts.existingHost(for: address.surface)?.send(.setStrip(label))
        }
    }
}
