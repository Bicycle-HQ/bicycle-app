import Foundation
import Base

extension Decide.TurnRules {
    var documentEditText: String {
        turn.text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Prefer the document the person named over whichever page retained
    /// writing focus. Never choose arbitrarily between two named notes.
    var documentEditTarget: Decide.BoardState.EditableSurface? {
        let words = Set(documentEditText.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let named = board.editables.filter {
            words.contains($0.kindID.lowercased())
                || (!$0.title.isEmpty && documentEditText.contains($0.title.lowercased()))
        }
        if named.count == 1 { return named[0] }
        if named.count > 1 {
            return named.first { $0.surface == board.writingFocus }
        }
        if let focused = board.editables.first(where: { $0.surface == board.writingFocus }) { return focused }
        if let address = jevTarget,
           let named = board.editables.first(where: { $0.surface == address.surface }) { return named }
        return board.editTarget
    }

    /// The unfinished merged request, then this segment. Rules still read `turn.text` to decide.
    var heardWords: String {
        [board.mergedRequest, turn.text].compactMap { $0 }.joined(separator: " ")
    }

    /// Sending resolves against briefs, not a stale note caret. A unique unsent or changed brief is
    /// safe; several require the person to name one.
    var documentSendTarget: Decide.BoardState.EditableSurface? {
        let candidates = board.editables.filter { $0.sendable }
        let words = Set(documentEditText.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let named = candidates.filter {
            words.contains($0.kindID.lowercased())
                || (!$0.title.isEmpty && documentEditText.contains($0.title.lowercased()))
        }
        if named.count == 1 { return named[0] }
        if named.count > 1 {
            return named.first { $0.surface == board.writingFocus }
        }
        if let target = documentEditTarget, target.sendable { return target }
        let pending = candidates.filter { !$0.sent || $0.changedSinceSent }
        if pending.count == 1 { return pending[0] }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// Without a highlight or a named section, staging finds the block matching the words.
    var splitSource: Address? {
        guard let target = documentEditTarget, target.sendable else { return nil }
        if let highlight = board.highlight, highlight.surface == target.surface,
           let part = highlight.part, target.blocks.contains(where: { $0.key == part }) {
            return highlight
        }
        let named = target.blocks.first {
            let section = Self.section($0.label).lowercased()
            return !section.isEmpty && documentEditText.contains(section)
        }
        return Address(surface: target.surface, part: named?.key)
    }

}
