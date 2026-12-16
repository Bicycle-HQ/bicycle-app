import Foundation
import Base

// Creating and focusing documents by voice. The document appears at once; its first draft lands in the background.

extension AppPlanStaging {

    public typealias DraftInput = @Sendable (String) async -> DocumentDraftInput

    static let drafterActor: Patch.Actor = .agent("drafter")

    public struct DocumentDesk: Sendable {
        public var mint: @Sendable @MainActor (DocumentKind, String) -> (surface: SurfaceID, document: EditableDocument)?
        public var document: @Sendable @MainActor (SurfaceID) -> EditableDocument?
        public var amend: @Sendable @MainActor (Address, [EditableBlock], Patch.Actor, Int) -> Int?
        public var focus: @Sendable @MainActor (SurfaceID) -> Bool
        public var notepad: (@Sendable @MainActor () -> SurfaceID?)?
        public var replace: (@Sendable @MainActor (SurfaceID, [EditableBlock], Patch.Actor) -> Int?)?

        public init(mint: @escaping @Sendable @MainActor (DocumentKind, String) -> (surface: SurfaceID, document: EditableDocument)?,
                    document: @escaping @Sendable @MainActor (SurfaceID) -> EditableDocument?,
                    amend: @escaping @Sendable @MainActor (Address, [EditableBlock], Patch.Actor, Int) -> Int?,
                    focus: @escaping @Sendable @MainActor (SurfaceID) -> Bool) {
            self.mint = mint
            self.document = document
            self.amend = amend
            self.focus = focus
        }

        public static func board(_ boardID: UUID, registry: CanvasCoordinatorRegistry) -> DocumentDesk {
            DocumentDesk(mint: { kind, title in
                guard let coordinator = registry.coordinator(for: boardID) else { return nil }
                let id = coordinator.mintEditable(kind: kind, title: title, cause: "voice")
                return coordinator.editableDocument(id).map { (id, $0) }
            }, document: { id in
                registry.coordinator(for: boardID)?.editableDocument(id)
            }, amend: { address, blocks, by, base in
                registry.coordinator(for: boardID)?.amendBlock(address, with: blocks, by: by, base: base)
            }, focus: { id in
                guard let coordinator = registry.coordinator(for: boardID) else { return false }
                // A minimized document (the notepad asked for again) opens.
                _ = coordinator.setMinimized(islandID: id, false)
                coordinator.setWritingFocus(id)
                return coordinator.showRequested(Address(surface: id))
            }).with(notepad: {
                registry.coordinator(for: boardID)?.notepadID
            }, replace: { id, blocks, by in
                registry.coordinator(for: boardID)?.replaceBlocks(id, with: blocks, by: by)
            })
        }

        func with(notepad: @escaping @Sendable @MainActor () -> SurfaceID?,
                  replace: @escaping @Sendable @MainActor (SurfaceID, [EditableBlock], Patch.Actor) -> Int?) -> DocumentDesk {
            var desk = self
            desk.notepad = notepad
            desk.replace = replace
            return desk
        }
    }

    public func useDrafting(_ drafter: any DocumentDrafting, draftInput: @escaping DraftInput) {
        drafting = (drafter, draftInput)
    }

    static func documentTitle(_ words: String, kind: DocumentKind) -> String {
        let first = words.split(whereSeparator: \.isWhitespace).prefix(6).joined(separator: " ")
        return first.isEmpty ? kind.displayName : first
    }

    /// A notepad request reuses the board's existing notepad, hidden or not.
    func createDocument(_ kindID: DocumentKind.ID) async -> [Decide.Action] {
        guard let documents = documentDesk,
              var kind = DocumentKinds.shipped.kind(kindID)
                ?? DocumentKinds.shipped.kind(DocumentKinds.defaultKindID) else { return [] }
        let words = await turnWords?() ?? ""
        let notepad = kind.id == DocumentKind.note.id
            && (Notepad.asksToStart(words) || Notepad.asksToNoteDown(words))
        if notepad, let lookup = documents.notepad, let existing = await lookup() {
            Trace.line("notepad exists \(existing): focused, not made again")
            return await focusDocument(existing)
        }
        if notepad { kind = Notepad.draftKind }
        let title = notepad ? Notepad.title : Self.documentTitle(words, kind: kind)
        guard let minted = await documents.mint(kind, title) else {
            Trace.line("document create \(kind.id): no board to mint on")
            return []
        }
        Trace.line("document created \(minted.surface) kind=\(kind.id)")
        // The notepad is shown in the same step as the line, or the view stays put.
        var shown: [Decide.Action] = []
        if notepad, await documents.focus(minted.surface) {
            shown = [.show(Address(surface: minted.surface))]
        }
        if let drafting {
            let (drafter, input) = drafting
            Task {
                guard let draft = await drafter.draft(kind: kind, input: await input(words)) else { return }
                await Self.land(draft, onto: minted, documents: documents)
            }
        }
        return [.openIsland(Address(surface: minted.surface))] + shown
    }

    /// A block the person has written in since the document was made keeps their text.
    @MainActor
    static func land(_ draft: DocumentDraft, onto minted: (surface: SurfaceID, document: EditableDocument),
                     documents: DocumentDesk) {
        for (address, blocks) in draft.amendments(onto: minted.document, surface: minted.surface) {
            guard let current = documents.document(minted.surface),
                  let block = current.blocks.first(where: { $0.id == address.part }),
                  block.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                Trace.line("document draft skipped \(address.part ?? "-") in \(minted.surface): written since")
                continue
            }
            // A section ending on a subheading gets an empty body block under it.
            var blocks = blocks
            if blocks.last?.kind == .heading {
                blocks.append(EditableBlock(id: EditableBlock.newID(), kind: .paragraph, markdown: ""))
            }
            _ = documents.amend(address, blocks, drafterActor, current.version)
        }
    }

    func focusDocument(_ surface: SurfaceID) async -> [Decide.Action] {
        guard let documents = documentDesk else { return [] }
        let moved = await documents.focus(surface)
        return moved ? [.show(Address(surface: surface))] : []
    }
}

// MARK: - The notepad keeper

extension AppPlanStaging {

    public typealias NotepadMessages = @Sendable () async -> [ConversationMessage]

    static let notepadActor: Patch.Actor = .agent("notepad")

    public func useNotepadKeeper(_ keeper: any NotepadKeeping, messages: @escaping NotepadMessages) {
        notepadKeeping = (keeper, messages)
    }

    public func notepadMarkdown() async -> String? {
        guard let documents = documentDesk, let lookup = documents.notepad,
              let id = await lookup() else { return nil }
        return await documents.document(id)?.markdown
    }

    /// Returns at once; nothing waits on it.
    public func notepadExchangeCompleted() {
        guard notepadKeeping != nil else { return }
        // A turn that made, focused or edited a document already did what was asked.
        if turnWroteDocument {
            Trace.line("notepad keeper skipped: the turn wrote a document")
            return
        }
        if notepadKeeperRunning {
            notepadKeeperAgain = true
            return
        }
        notepadKeeperRunning = true
        Task { await self.keepNotepad() }
    }

    private func keepNotepad() async {
        repeat {
            notepadKeeperAgain = false
            await keepNotepadOnce()
        } while notepadKeeperAgain
        notepadKeeperRunning = false
    }

    private func keepNotepadOnce() async {
        guard let keeping = notepadKeeping, let documents = documentDesk,
              let lookup = documents.notepad, let replace = documents.replace,
              let id = await lookup(), let before = await documents.document(id) else { return }
        let words = before.markdown.split(whereSeparator: \.isWhitespace).count
        guard words < Notepad.wordCap else {
            Trace.line("notepad keeper skipped: notepad holds \(words) words (cap \(Notepad.wordCap))")
            return
        }
        let exchange = await keeping.messages()
        let bullets = await keeping.keeper.additions(notepad: before.markdown, exchange: exchange)
        guard !bullets.isEmpty else { return }
        let landed = await MainActor.run { () -> Int? in
            guard let now = documents.document(id) else { return nil }
            return replace(id, Self.appending(bullets, to: now.blocks), Self.notepadActor)
        }
        Trace.line("notepad keeper added \(bullets.count) bullet(s) to \(id) version=\(landed.map(String.init) ?? "none")")
    }

    /// Merged into the last block when it is an empty body block or a list, else a new list block.
    public static func appending(_ bullets: [String], to blocks: [EditableBlock]) -> [EditableBlock] {
        let list = bullets.map { "- " + $0 }.joined(separator: "\n")
        guard let last = blocks.last, last.kind != .heading else {
            return blocks + EditableBlock.split(list, keeping: EditableBlock.newID())
        }
        let text = last.markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let isList = !text.isEmpty && text.components(separatedBy: "\n").allSatisfy {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.isEmpty || line.hasPrefix("- ") || line.hasPrefix("* ") || $0.hasPrefix("  ")
        }
        guard text.isEmpty || isList else {
            return blocks + EditableBlock.split(list, keeping: EditableBlock.newID())
        }
        let merged = text.isEmpty ? list : text + "\n" + list
        return blocks.dropLast() + EditableBlock.split(merged, keeping: last.id)
    }
}
