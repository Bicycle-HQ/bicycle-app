import Foundation
import Base

// Dictate shows the raw words as pending text, then one cleanup call replaces them. Instruct
// rewrites only the addressed block (`BlockMerge`).

@MainActor public final class EditableDocumentEditor {
    public typealias Context = @Sendable @MainActor () async -> (terms: [String], conversation: [ConversationMessage])

    public static let selectionSeparator: Character = "\u{1F}"

    private let coordinator: @MainActor () -> BoardCanvasCoordinator?
    private let composer: any BlockEditComposing
    private let context: Context
    private let model: String

    public init(coordinator: @escaping @MainActor () -> BoardCanvasCoordinator?, composer: any BlockEditComposing,
                context: @escaping Context, model: String) {
        self.coordinator = coordinator
        self.composer = composer
        self.context = context
        self.model = model
    }

    /// `shape` is the block's written shape (`TurnPlan.blockShape`); nil keeps it.
    public func edit(_ address: Address, words: String, mode: Decide.EditMode, atCaret: Bool,
                     shape: JevAnswers.BlockShape? = nil) async -> Bool {
        let board = coordinator()
        let editID = "e-" + String(UUID().uuidString.lowercased().prefix(8))
        let section = address.part.flatMap { board?.sectionName(address.surface, blockID: $0) }
        board?.beginEditing(address.surface, editID: editID, section: section,
                            source: mode == .dictate ? "dictate" : "instruct")
        let changed = await perform(address, words: words, mode: mode, atCaret: atCaret, shape: shape)
        coordinator()?.endEditing(address.surface, editID: editID, failed: !changed)
        return changed
    }

    private func perform(_ address: Address, words: String, mode: Decide.EditMode, atCaret: Bool,
                         shape: JevAnswers.BlockShape?) async -> Bool {
        guard let part = address.part, let board = coordinator(),
              let doc = board.editableDocument(address.surface), let block = doc.block(part) else {
            Trace.line("document edit dropped: no block at \(address.traceName)")
            return false
        }
        let base = doc.version
        let baseMarkdown = block.markdown
        let section = board.sectionName(address.surface, blockID: part)

        switch mode {
        case .dictate:
            let raw = words.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return false }
            // Shaped words (list, steps, table) are whole blocks, so they land when the cleanup returns.
            let pendingHost = shape == nil ? board.hosts.existingHost(for: address.surface) : nil
            let pendingGeneration = pendingHost?.pageGeneration
            let live = pendingHost != nil
            let pendingID = "p-" + UUID().uuidString.lowercased()
            if live { board.pushPending(address, pendingID: pendingID, text: raw, atCaret: atCaret) }
            let (terms, conversation) = await context()
            let cleaned = await composer.compose(BlockEditInput(
                mode: .dictate, blockMarkdown: baseMarkdown, section: section, words: raw,
                documentMarkdown: doc.markdown, terms: terms, conversation: conversation, shape: shape))
            Trace.line("document dictate id=\(address.surface) block=\(part) live=\(live)"
                       + " cleaned=\(cleaned != nil) shape=\(shape?.rawValue ?? "keep")")
            // The page replaces its pending span and posts `docSaved(.settled)`, which stores the version.
            if let pendingHost,
               board.hosts.existingHost(for: address.surface) === pendingHost,
               pendingHost.pageGeneration == pendingGeneration {
                board.settlePending(address.surface, pendingID: pendingID, text: cleaned)
                return true
            }
            guard let now = board.editableDocument(address.surface), let current = now.block(part) else {
                return false
            }
            let text = cleaned ?? raw
            if shape != nil {
                let merged = current.markdown.isEmpty ? text : current.markdown + "\n\n" + text
                return board.amendBlock(address, with: EditableBlock.split(merged, keeping: part),
                                        by: .agent(model), base: now.version) != nil
            }
            let merged = current.markdown.isEmpty ? text : current.markdown + " " + text
            return board.amendBlock(address, with: [EditableBlock(id: part, kind: current.kind, markdown: merged)],
                                    by: .agent(model), base: now.version) != nil

        case .instruct:
            let (selected, rawInstruction) = Self.splitSelection(words)
            let (terms, conversation) = await context()
            guard let instruction = Self.resolvingReference(rawInstruction, conversation: conversation) else {
                Trace.line("document instruct: no conversation content for reference")
                return false
            }
            guard let rewrite = await composer.compose(BlockEditInput(
                mode: .instruct(selected: selected), blockMarkdown: baseMarkdown, section: section,
                words: instruction, documentMarkdown: doc.markdown, terms: terms, conversation: conversation,
                shape: shape))
            else {
                Trace.line("document instruct id=\(address.surface) block=\(part): no rewrite, nothing changed")
                return false
            }
            guard let now = board.editableDocument(address.surface), let current = now.block(part) else {
                Trace.line("document instruct id=\(address.surface) block=\(part): block gone, rewrite dropped")
                return false
            }
            // Text typed in the block while the call ran is appended after the rewrite.
            let landed = current.markdown == baseMarkdown
                ? rewrite
                : BlockMerge.landing(rewrite: rewrite, base: baseMarkdown, current: current.markdown)
            Trace.line("document instruct id=\(address.surface) block=\(part) shape=\(shape?.rawValue ?? "keep")")
            if now.version != base {
                Trace.line("document instruct id=\(address.surface) block=\(part) landed on v\(now.version)"
                           + " (base v\(base)) typed=\(current.markdown != baseMarkdown)")
            }
            return board.amendBlock(address, with: EditableBlock.split(landed, keeping: part),
                                    by: .agent(model), base: now.version) != nil
        }
    }

    /// So the instruction itself never becomes the note's content and missing context is not invented.
    static func resolvingReference(_ instruction: String, conversation: [ConversationMessage]) -> String? {
        let lower = instruction.lowercased()
        let references = ["add that to", "add this to", "put that in", "put this in", "append that", "what we discussed", "what you said", "those details", "that information", "the above"]
        guard references.contains(where: lower.contains) else { return instruction }
        let meaningful = conversation.filter {
            guard $0.role != .context else { return false }
            let text = $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.count >= 24 && text.caseInsensitiveCompare(instruction) != .orderedSame
                && !references.contains(where: text.lowercased().contains)
                && !text.lowercased().hasPrefix("okay, ")
                && !text.lowercased().hasPrefix("updating that")
        }
        guard let referenced = meaningful.last else { return nil }
        return instruction + "\n\nReferenced conversation content (use this information, not the editing request):\n"
            + String(referenced.text.prefix(8_000))
    }

    /// Highlighted passage, U+001F, then the words; or the words alone.
    static func splitSelection(_ words: String) -> (selected: String?, words: String) {
        guard let index = words.firstIndex(of: selectionSeparator) else { return (nil, words) }
        let selected = String(words[..<index]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rest = String(words[words.index(after: index)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (selected.isEmpty ? nil : selected, rest)
    }
}
