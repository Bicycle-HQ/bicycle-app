import Foundation
import Base

// The current document rides in the island's journaled object, so every write goes through
// `applyJournaled`. Each write that changes `version` is one stored version.

extension BoardCanvasCoordinator {

    // MARK: - Minting

    @discardableResult
    public func mintEditable(kind: DocumentKind, title: String, blocks: [EditableBlock]? = nil,
                             parentIslandID: String? = nil, cause: String) -> SurfaceID {
        let id = "doc-\(UUID().uuidString.lowercased())"
        var editable = EditableDocument.seeded(kind: kind, title: title)
        if let blocks { editable.blocks = EditableBlock.oneNodeEach(blocks) }
        let result = mintIsland(id: id, type: NativeIslandCatalog.document.type, title: title, document: nil,
                                parentIslandID: parentIslandID, editable: editable, cause: cause)
        if case .applied = result {
            editableHistory[id] = [DocumentVersion(version: editable.version, blocks: editable.blocks,
                                                   patch: nil, at: Date())]
            setWritingFocus(id)
        }
        return id
    }

    // MARK: - Reading

    public func editableDocument(_ id: SurfaceID) -> EditableDocument? {
        document[id]?.island?.editable
    }

    /// The first by id if there were ever two.
    public var notepadID: SurfaceID? {
        document.objects.values
            .filter { object in
                guard !object.hidden, let editable = object.island?.editable else { return false }
                return Notepad.isNotepad(kindID: editable.kindID, title: editable.title)
            }
            .map(\.id).sorted().first
    }

    public func editableMarkdown(_ id: SurfaceID) -> String? {
        editableDocument(id)?.markdown
    }

    public func editableBlocks(_ id: SurfaceID) -> [JevAnswers.Option] {
        editableDocument(id)?.partOptions ?? []
    }

    public func hasLivePage(_ id: SurfaceID) -> Bool {
        hosts.existingHost(for: id) != nil
    }

    public func versions(_ id: SurfaceID) -> [DocumentVersion] {
        editableHistory[id] ?? []
    }

    // MARK: - Writes

    @discardableResult
    public func amendBlock(_ address: Address, with blocks: [EditableBlock], by: Patch.Actor, base: Int) -> Int? {
        guard let part = address.part, !blocks.isEmpty,
              let doc = editableDocument(address.surface),
              let index = doc.blocks.firstIndex(where: { $0.id == part }) else { return nil }
        var next = doc.blocks
        next.replaceSubrange(index...index, with: blocks)
        // A split whose blocks do not keep the original id removes it.
        let removed = blocks.contains { $0.id == part } ? [] : [part]
        return writeBlocks(address.surface, next, part: part, by: by, base: base,
                           changed: blocks.map(\.id), removed: removed, mark: Self.isModel(by))
    }

    @discardableResult
    public func insertBlock(_ block: EditableBlock, after: String?, in id: SurfaceID, by: Patch.Actor,
                            asset: DocumentAsset? = nil) -> Int? {
        guard let doc = editableDocument(id), doc.block(block.id) == nil else { return nil }
        var next = doc.blocks
        if let after {
            guard let index = next.firstIndex(where: { $0.id == after }) else { return nil }
            next.insert(block, at: index + 1)
        } else {
            next.append(block)
        }
        return writeBlocks(id, next, part: block.id, by: by, base: doc.version,
                           changed: [block.id], removed: [], mark: Self.isModel(by), asset: asset)
    }

    @discardableResult
    public func replaceBlocks(_ id: SurfaceID, with blocks: [EditableBlock], by: Patch.Actor) -> Int? {
        replaceBlocks(id, with: blocks, by: by, undoes: nil)
    }

    private func replaceBlocks(_ id: SurfaceID, with blocks: [EditableBlock], by: Patch.Actor, undoes: Int?) -> Int? {
        guard let doc = editableDocument(id) else { return nil }
        let old = Dictionary(doc.blocks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = Set(blocks.map(\.id))
        let changed = blocks.filter { old[$0.id] != $0 }.map(\.id)
        let removed = doc.blocks.map(\.id).filter { !kept.contains($0) }
        return writeBlocks(id, blocks, part: nil, by: by, base: doc.version,
                           changed: changed, removed: removed, mark: Self.isModel(by), undoes: undoes)
    }

    /// A save whose `base` is older than the current version is still stored: it is the person's text.
    public func saveFromPage(_ id: SurfaceID, base: Int, blocks: [EditableBlock], changed: [String],
                             reason: IslandInbound.DocSaveReason) {
        guard let doc = editableDocument(id) else { return }
        Trace.line("document saved id=\(id) base=\(base) current=\(doc.version) reason=\(reason.rawValue)"
                   + " changed=\(changed.count)")
        let stored: Int
        if blocks == doc.blocks {
            stored = doc.version
        } else {
            let kept = Set(blocks.map(\.id))
            let edited = changed.filter { kept.contains($0) }
            // One changed block is a change to that block, even a deletion; several is a whole-document change.
            let part = changed.count == 1 ? changed[0] : nil
            let removed = doc.blocks.map(\.id).filter { !kept.contains($0) }
            guard let version = storeBlocks(id, blocks, part: part, by: .localPerson, base: base,
                                            edited: edited, removed: removed, mark: reason == .settled,
                                            lastEdited: part.flatMap { kept.contains($0) ? $0 : nil } ?? edited.last)
            else { return }
            stored = version
        }
        // The store split a block the page sent as one: the page shows the stored blocks.
        if editableDocument(id)?.blocks != blocks, stored != doc.version {
            pushLoadDocument(id)
        } else {
            hosts.existingHost(for: id)?.send(.setVersion(stored))
        }
        refreshDocumentHeader(id)
    }

    public func setBriefOrigin(_ id: SurfaceID, _ origin: EditableBriefOrigin) {
        guard var object = document[id], var editable = object.island?.editable else { return }
        editable.dispatchOrigin = origin
        object.island?.editable = editable
        _ = applyJournaled(CanvasWrite(op: .update(object), baseRevision: object.revision, author: .model))
    }

    /// Not a new version.
    public func setSent(_ id: SurfaceID, _ record: SentRecord) {
        guard var object = document[id], var editable = object.island?.editable else { return }
        editable.sent = record
        object.island?.editable = editable
        _ = applyJournaled(CanvasWrite(op: .update(object), baseRevision: object.revision, author: .model))
        refreshDocumentHeader(id)
    }

    public func requestDocumentAction(_ id: SurfaceID, action: String) {
        if let host = hosts.existingHost(for: id) { host.send(.commitDocumentAction(action)) }
        else { onDocumentAction?(id, action) }
    }

    func approvalStatus(_ id: SurfaceID, _ doc: EditableDocument) -> String? {
        guard DocumentKinds.shipped.kind(doc.kindID)?.approveLabel != nil else { return nil }
        guard let version = approvedDocuments[id] else { return "Draft · not approved" }
        return doc.version == version ? "Approved v\(version)" : "Edited after approval"
    }

    public func setApproved(_ id: SurfaceID, version: Int, status: String? = nil) {
        approvedDocuments[id] = version
        refreshDocumentHeader(id)
        if let status { hosts.existingHost(for: id)?.send(.setStatus(status)) }
    }

    public func refreshDocumentHeader(_ id: SurfaceID) {
        guard let doc = editableDocument(id) else { return }
        if let approval = approvalStatus(id, doc) {
            hosts.existingHost(for: id)?.send(.setStatus(approval))
            hosts.existingHost(for: id)?.send(.setActions(documentActions(doc, id: id)))
            return
        }
        let status = doc.sent.map { doc.changedSinceSent ? "Edited since v\($0.version) was sent" : "Sent v\($0.version)" }
            ?? (DocumentKinds.shipped.kind(doc.kindID)?.send == nil ? nil : "Draft · not sent")
        hosts.existingHost(for: id)?.send(.setStatus(status))
        hosts.existingHost(for: id)?.send(.setActions(documentActions(doc, id: id)))
    }

    public static let approveDesignAction = "approveDesign"
    public static let buildDesignAction = "buildDesign"

    private func documentActions(_ doc: EditableDocument, id: SurfaceID? = nil) -> [DocumentLoad.Action] {
        // The notepad's words go to the conversation as a turn, which sends the notepad to a new agent.
        if Notepad.isNotepad(kindID: doc.kindID, title: doc.title) {
            return [.init(id: Notepad.sendAction, label: Notepad.sendLabel)]
        }
        // Approve until approved, then Build it; an edit after approval asks for approval again.
        if let kind = DocumentKinds.shipped.kind(doc.kindID), let approve = kind.approveLabel {
            if let id, let version = approvedDocuments[id], version == doc.version {
                return [.init(id: Self.buildDesignAction, label: "Build it")]
            }
            return [.init(id: Self.approveDesignAction, label: approve)]
        }
        guard let kind = DocumentKinds.shipped.kind(doc.kindID), kind.send != nil else { return [] }
        guard let _ = doc.sent else { return [.init(id: "send", label: kind.sendLabel ?? "Send")] }
        return doc.changedSinceSent ? [.init(id: "sendChanges", label: "Send changes"),
                                       .init(id: "discardChanges", label: "Discard changes")] : []
    }

    // MARK: - Undo

    @discardableResult
    public func undoChange(in id: SurfaceID, blockID: String?) -> (patch: Patch, version: Int)? {
        guard let doc = editableDocument(id) else { return nil }
        let history = versions(id)
        let used = EditableHistory.versionsUsedByUndo(history)
        guard let index = history.indices.reversed().first(where: { index in
            guard index > 0, !used.contains(history[index].version),
                  let patch = history[index].patch else { return false }
            return blockID == nil || patch.address.part == blockID
        }), let patch = history[index].patch else { return nil }
        let undone = history[index]
        let previous = history[index - 1]

        let made: Int?
        if let part = patch.address.part {
            // Blocks the change added (a split) go away; a block it created is removed.
            let before = Set(previous.blocks.map(\.id))
            let added = Set(undone.blocks.map(\.id)).subtracting(before).subtracting([part])
            var next = doc.blocks.filter { !added.contains($0.id) }
            var changed: [String] = []
            if let old = previous.blocks.first(where: { $0.id == part }) {
                if let current = next.firstIndex(where: { $0.id == part }) {
                    next[current] = old
                } else {
                    let predecessor = previous.blocks.prefix { $0.id != part }.last { prior in
                        next.contains { $0.id == prior.id }
                    }
                    let at = predecessor.flatMap { p in next.firstIndex { $0.id == p.id } }.map { $0 + 1 } ?? 0
                    next.insert(old, at: at)
                }
                changed = [part]
            } else {
                next.removeAll { $0.id == part }
            }
            let removed = doc.blocks.map(\.id).filter { id in !next.contains { $0.id == id } }
            made = writeBlocks(id, next, part: part, by: .localPerson, base: doc.version,
                               changed: changed, removed: removed, mark: false, undoes: undone.version)
        } else {
            made = replaceBlocks(id, with: previous.blocks, by: .localPerson, undoes: undone.version)
        }
        guard let made else { return nil }
        Trace.line("document undo id=\(id) undid=v\(undone.version) made=v\(made)")
        onChangeUndone?(id, patch, undone.version)
        return (patch, undone.version)
    }

    // MARK: - Pending dictation

    public func pushPending(_ address: Address, pendingID: String, text: String, atCaret: Bool) {
        guard let part = address.part else { return }
        hosts.existingHost(for: address.surface)?.send(
            .insertPending(pendingID: pendingID, blockID: part, text: text, atCaret: atCaret))
    }

    public func settlePending(_ id: SurfaceID, pendingID: String, text: String?) {
        hosts.existingHost(for: id)?.send(.settlePending(pendingID: pendingID, text: text))
    }

    // MARK: - Writing focus and caret

    public func setWritingFocus(_ id: SurfaceID?) {
        let old = writingFocus
        writingFocus = id
        if let old, old != id {
            // A change stays marked until writing focus ends.
            clearMarks(old)
            hosts.existingHost(for: old)?.send(.setFocus(active: false, blockID: nil))
            if editableCaret?.surface != old {
                // An edit in flight keeps its status.
                hosts.existingHost(for: old)?.send(.setStrip(editingStatus(old)))
            }
        }
        if let id {
            hosts.existingHost(for: id)?.send(.setFocus(active: true, blockID: focusBlockID(id)))
            hosts.existingHost(for: id)?.send(.setStrip(currentStrip(id)))
        }
        Trace.line("document writing focus \(old ?? "none") -> \(id ?? "none")")
    }

    public func boardTapped(on islandID: String?) {
        guard let focus = writingFocus, islandID != focus else { return }
        setWritingFocus(nil)
    }

    func handleEditableInbound(islandID: String, _ inbound: IslandInbound) {
        switch inbound {
        case .docSaved(let base, let blocks, let changed, let reason, _):
            saveFromPage(islandID, base: base, blocks: blocks, changed: changed, reason: reason)
        case .docCaret(let blockID, let selectedText):
            setCaret(islandID, blockID: blockID, selectedText: selectedText)
        case .docUndoBlock(let blockID):
            undoChange(in: islandID, blockID: blockID)
        case .docAction(let action):
            Trace.line("document action id=\(islandID) \(action)")
            onDocumentAction?(islandID, action)
        case .docEscape:
            if writingFocus == islandID { setWritingFocus(nil) }
        case .docTyping(let blockID):
            Trace.line("document typing id=\(islandID) block=\(blockID)")
        case .docImage(let afterBlockID, let filename, let mediaType, let base64):
            Trace.line("document image id=\(islandID) after=\(afterBlockID ?? "none") \(filename) \(mediaType)")
            insertImage(islandID, afterBlockID: afterBlockID, mediaType: mediaType, base64: base64)
        default:
            break
        }
    }

    // MARK: - Page load

    func pushLoadDocument(_ id: SurfaceID) {
        repairBlocks(id)
        guard let doc = editableDocument(id), let host = hosts.existingHost(for: id) else { return }
        let focused = writingFocus == id
        host.send(.loadDocument(DocumentLoad(
            docID: id, kindID: doc.kindID, title: doc.title, version: doc.version, blocks: doc.blocks,
            marked: doc.markedBlockIDs, strip: currentStrip(id),
            focus: DocumentLoad.Focus(active: focused, blockID: focused ? focusBlockID(id) : nil),
            status: approvalStatus(id, doc) ?? doc.sent.map { doc.changedSinceSent ? "Edited since v\($0.version) was sent" : "Sent v\($0.version)" } ?? (DocumentKinds.shipped.kind(doc.kindID)?.send == nil ? nil : "Draft · not sent"),
            actions: documentActions(doc, id: id), assets: imageAssets(id, doc.blocks)
        )))
    }

    // MARK: - Images

    /// An unknown `afterBlockID` appends. An empty document reloads the page: `applyBlock` needs an anchor.
    private func insertImage(_ id: SurfaceID, afterBlockID: String?, mediaType: String, base64: String) {
        guard editableDocument(id) != nil else { return }
        let root = imageRoot, board = boardID
        trackImageWork(Task { [weak self] in
            let drop = await Task.detached(priority: .userInitiated) { () -> SavedImageDrop in
                guard let data = Data(base64Encoded: base64), !data.isEmpty else {
                    return .failed("base64 does not decode")
                }
                do {
                    let url = try DocumentImageFiles.save(data, mediaType: mediaType, islandID: id,
                                                          boardID: board, root: root)
                    guard let preview = DocumentImageFiles.storedPreviewDataURL(for: url) else {
                        try? FileManager.default.removeItem(at: url)
                        return .failed("file does not decode as an image")
                    }
                    return .saved(url, preview)
                } catch {
                    return .failed("save failed \(error.localizedDescription)")
                }
            }.value
            self?.finishImage(id, afterBlockID: afterBlockID, drop)
        })
    }

    private func finishImage(_ id: SurfaceID, afterBlockID: String?, _ drop: SavedImageDrop) {
        guard case .saved(let url, let preview) = drop else {
            if case .failed(let reason) = drop {
                Trace.line("document image id=\(id) dropped: \(reason)")
                hosts.existingHost(for: id)?.send(.imageFailed(text: "Could not save the image. Try pasting or dropping it again.",
                                            afterBlockID: afterBlockID))
            }
            return
        }
        guard let doc = editableDocument(id) else {
            Trace.line("document image id=\(id) dropped: the document is gone")
            return
        }
        if let preview {
            imagePreviews[url.path] = preview
        } else {
            Trace.line("document image id=\(id) saved, but it does not decode as an image: no preview")
        }
        let block = EditableBlock(id: EditableBlock.newID(), kind: .image, markdown: "![](\(url.path))")
        let asset = DocumentAsset(path: url.path, dataURL: preview ?? "")
        if let last = doc.blocks.last?.id {
            let anchor = afterBlockID.flatMap { doc.block($0) == nil ? nil : $0 } ?? last
            insertBlock(block, after: anchor, in: id, by: .localPerson, asset: asset)
        } else {
            guard storeBlocks(id, [block], part: block.id, by: .localPerson, base: doc.version,
                              edited: [block.id], mark: false) != nil else { return }
            pushLoadDocument(id)
        }
    }

    /// Nothing is decoded here; a missing sidecar's preview arrives later via `deliverPreview`.
    private func imageAssets(_ id: SurfaceID, _ blocks: [EditableBlock]) -> [String: String] {
        var assets: [String: String] = [:]
        for block in blocks where block.kind == .image {
            for path in DocumentImageFiles.imagePaths(in: block.markdown) where assets[path] == nil {
                if let cached = imagePreviews[path] {
                    assets[path] = cached
                } else if let stored = DocumentImageFiles.storedPreviewDataURL(for: URL(fileURLWithPath: path)) {
                    imagePreviews[path] = stored
                    assets[path] = stored
                } else if FileManager.default.fileExists(atPath: path) {
                    makePreview(path, for: id)
                }
            }
        }
        return assets
    }

    private func makePreview(_ path: String, for id: SurfaceID) {
        guard imagePreviewsInFlight.insert(path).inserted else { return }
        trackImageWork(Task { [weak self] in
            let jpeg = await Task.detached(priority: .utility) {
                DocumentImageFiles.writePreview(for: URL(fileURLWithPath: path))
            }.value
            self?.deliverPreview(path, jpeg: jpeg, to: id)
        })
    }

    private func deliverPreview(_ path: String, jpeg: Data?, to id: SurfaceID) {
        imagePreviewsInFlight.remove(path)
        guard let jpeg else {
            Trace.line("document image id=\(id) preview failed: \(path) does not decode")
            return
        }
        let preview = DocumentImageFiles.dataURL(jpeg: jpeg)
        imagePreviews[path] = preview
        guard let doc = editableDocument(id), let host = hosts.existingHost(for: id) else { return }
        for block in doc.blocks where block.kind == .image && DocumentImageFiles.imagePaths(in: block.markdown).contains(path) {
            host.send(.applyBlock(version: doc.version, block: block, insertAfter: nil, byModel: false, mark: false,
                                  asset: DocumentAsset(path: path, dataURL: preview)))
        }
    }

    private func trackImageWork(_ work: Task<Void, Never>) {
        #if DEBUG
        imageWorkForTests.append(work)
        #endif
    }

    #if DEBUG
    func waitForImageWork() async {
        while !imageWorkForTests.isEmpty {
            let work = imageWorkForTests
            imageWorkForTests = []
            for task in work { await task.value }
        }
    }
    #endif

    private var imageRoot: URL {
        #if DEBUG
        if let root = imageRootForTests { return root }
        #endif
        return DocumentImageFiles.defaultRoot
    }

    // MARK: - Private

    /// Older documents can hold a block the page cannot load; split in place as the same version.
    private func repairBlocks(_ id: SurfaceID) {
        guard var object = document[id], var editable = object.island?.editable else { return }
        let repaired = EditableBlock.oneNodeEach(editable.blocks)
        guard repaired != editable.blocks else { return }
        editable.blocks = repaired
        object.island?.editable = editable
        guard case .applied = applyJournaled(CanvasWrite(op: .update(object), baseRevision: object.revision,
                                                         author: .user)) else { return }
        if let last = editableHistory[id]?.indices.last, editableHistory[id]?[last].version == editable.version {
            editableHistory[id]?[last].blocks = repaired
        }
        Trace.line("document repaired id=\(id) v\(editable.version) blocks=\(repaired.count)")
    }

    /// Journaled so a reload's `marked` does not bring them back. Not a new version.
    private func clearMarks(_ id: SurfaceID) {
        guard var object = document[id], var editable = object.island?.editable,
              !editable.markedBlockIDs.isEmpty else { return }
        editable.markedBlockIDs = []
        object.island?.editable = editable
        _ = applyJournaled(CanvasWrite(op: .update(object), baseRevision: object.revision, author: .user))
        hosts.existingHost(for: id)?.send(.clearMarks)
    }

    private static func isModel(_ actor: Patch.Actor) -> Bool {
        if case .agent = actor { return true }
        return false
    }

    private func setCaret(_ id: SurfaceID, blockID: String?, selectedText: String?) {
        guard let blockID else {
            if editableCaret?.surface == id { editableCaret = nil }
            if editableHighlight?.address.surface == id { editableHighlight = nil }
            hosts.existingHost(for: id)?.send(.setStrip(currentStrip(id)))
            return
        }
        let address = Address(surface: id, part: blockID)
        // A change stays marked until the caret moves to another block.
        let previousBlock = editableCaret?.surface == id ? editableCaret?.part : nil
        if blockID != previousBlock, editableDocument(id)?.markedBlockIDs.contains(blockID) == false {
            clearMarks(id)
        }
        editableCaret = address
        if let selectedText, !selectedText.isEmpty {
            editableHighlight = (address, selectedText)
        } else {
            editableHighlight = nil
        }
        hosts.existingHost(for: id)?.send(.setStrip(currentStrip(id)))
    }

    // MARK: Edit in flight

    func editingStatus(_ id: SurfaceID) -> String? {
        if let edits = editsInFlight[id], let newest = edits.last {
            let what = briefLike(id) ? "the brief" : "the document"
            let section = newest.section.flatMap { $0.isEmpty ? nil : $0 }
            return "Editing \(what)…" + (section.map { " (\($0))" } ?? "")
        }
        if let failure = editFailures[id], failure.until > Date() { return failure.text }
        return nil
    }

    private func briefLike(_ id: SurfaceID) -> Bool {
        guard let doc = editableDocument(id) else { return false }
        return DocumentKinds.shipped.kind(doc.kindID)?.approveLabel != nil || doc.kindID.lowercased().contains("brief")
    }

    public func beginEditing(_ id: SurfaceID, editID: String, section: String?, source: String) {
        guard editableDocument(id) != nil else { return }
        editsInFlight[id, default: []].append((editID, section))
        editFailures[id] = nil
        Trace.line("document editing start id=\(id) edit=\(editID) source=\(source)"
                   + " section=\"\(section ?? "-")\" shown=\(hosts.existingHost(for: id) != nil)")
        hosts.existingHost(for: id)?.send(.setStrip(currentStrip(id)))
    }

    public func endEditing(_ id: SurfaceID, editID: String, failed: Bool) {
        guard var edits = editsInFlight[id], let index = edits.firstIndex(where: { $0.id == editID }) else { return }
        let section = edits[index].section
        edits.remove(at: index)
        editsInFlight[id] = edits.isEmpty ? nil : edits
        if failed {
            let what = briefLike(id) ? "the brief" : "the document"
            editFailures[id] = ("Could not change \(what)" + (section.map { " (\($0))" } ?? "") + ". Nothing was changed.",
                                Date().addingTimeInterval(Self.editFailureShown))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.editFailureShown * 1_000_000_000))
                guard let self, let failure = self.editFailures[id], failure.until <= Date() else { return }
                self.editFailures[id] = nil
                self.hosts.existingHost(for: id)?.send(.setStrip(self.currentStrip(id)))
            }
        }
        Trace.line("document editing end id=\(id) edit=\(editID) outcome=\(failed ? "failed" : "landed")"
                   + " still_in_flight=\(edits.count)")
        hosts.existingHost(for: id)?.send(.setStrip(currentStrip(id)))
    }

    /// Seconds.
    static let editFailureShown: TimeInterval = 5

    public func refreshEditableVoiceStrips() {
        for object in document.objects.values where object.island?.editable != nil {
            hosts.existingHost(for: object.id)?.send(.setStrip(currentStrip(object.id)))
        }
    }

    private func currentStrip(_ id: SurfaceID) -> String? {
        if let status = editingStatus(id) { return status }
        let block = editableCaret?.surface == id ? editableCaret?.part
            : (writingFocus == id ? focusBlockID(id) : nil)
        guard let block, let section = sectionName(id, blockID: block) else { return nil }
        return stripText?(section)
    }

    private func focusBlockID(_ id: SurfaceID) -> String? {
        guard let doc = editableDocument(id) else { return nil }
        if let last = doc.lastEditedBlockID, doc.block(last) != nil { return last }
        return doc.blocks.last?.id
    }

    func sectionName(_ id: SurfaceID, blockID: String) -> String? {
        guard let doc = editableDocument(id),
              let index = doc.blocks.firstIndex(where: { $0.id == blockID }) else { return nil }
        guard let heading = doc.blocks[...index].last(where: { $0.kind == .heading }) else { return nil }
        let line = heading.markdown.split(separator: "\n", omittingEmptySubsequences: false).first ?? ""
        let name = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    @discardableResult
    private func writeBlocks(_ id: SurfaceID, _ blocks: [EditableBlock], part: String?, by: Patch.Actor, base: Int,
                             changed: [String], removed: [String], mark: Bool,
                             asset: DocumentAsset? = nil, undoes: Int? = nil) -> Int? {
        guard let version = storeBlocks(id, blocks, part: part, by: by, base: base,
                                        edited: changed, removed: removed, mark: mark, undoes: undoes)
        else { return nil }
        guard let host = hosts.existingHost(for: id), let doc = editableDocument(id) else { return version }
        let byModel = Self.isModel(by)
        let previousIDs = Set(versions(id).dropLast().last?.blocks.map(\.id) ?? [])
        // `applyBlock` can only insert after a block, so a new top block reloads the page.
        if !previousIDs.isEmpty, let first = doc.blocks.first, !previousIDs.contains(first.id) {
            pushLoadDocument(id)
            return version
        }
        for blockID in removed {
            host.send(.removeBlock(version: version, blockID: blockID))
        }
        // Blocks the store split off a changed block are new to the page too.
        let given = Set(blocks.map(\.id))
        let pushed = Set(changed).union(doc.blocks.map(\.id).filter { !given.contains($0) })
        for blockID in doc.blocks.map(\.id) where pushed.contains(blockID) {
            guard let index = doc.blocks.firstIndex(where: { $0.id == blockID }) else { continue }
            let insertAfter = previousIDs.contains(blockID) ? nil : (index > 0 ? doc.blocks[index - 1].id : nil)
            host.send(.applyBlock(version: version, block: doc.blocks[index], insertAfter: insertAfter,
                                  byModel: byModel, mark: mark && byModel,
                                  asset: blockID == part ? asset : nil))
        }
        return version
    }

    /// Every stored block is one editor node: a block holding more is split here, and the splits count as edited.
    private func storeBlocks(_ id: SurfaceID, _ given: [EditableBlock], part: String?, by: Patch.Actor, base: Int,
                             edited: [String], removed: [String] = [], mark: Bool,
                             lastEdited: String? = nil, undoes: Int? = nil) -> Int? {
        guard var object = document[id], var editable = object.island?.editable else { return nil }
        let blocks = EditableBlock.oneNodeEach(given)
        let givenIDs = Set(given.map(\.id))
        let edited = edited + blocks.map(\.id).filter { !givenIDs.contains($0) }
        editable.blocks = blocks
        editable.version += 1
        let existing = Set(blocks.map(\.id))
        var marked = editable.markedBlockIDs.filter { existing.contains($0) && !removed.contains($0) }
        if mark {
            for blockID in edited where !marked.contains(blockID) { marked.append(blockID) }
        } else {
            marked.removeAll { edited.contains($0) }
        }
        editable.markedBlockIDs = marked
        if let last = lastEdited ?? part ?? edited.last, existing.contains(last) { editable.lastEditedBlockID = last }
        editable.lastPatch = Patch(address: Address(surface: id, part: part), by: by, base: base, undoes: undoes)
        object.island?.editable = editable
        let author: CanvasObject.Author = Self.isModel(by) ? .model : .user
        guard case .applied = applyJournaled(CanvasWrite(op: .update(object), baseRevision: object.revision,
                                                         author: author)) else { return nil }
        editableHistory[id, default: []].append(
            DocumentVersion(version: editable.version, blocks: blocks, patch: editable.lastPatch, at: Date()))
        Trace.line("document version id=\(id) v\(editable.version) part=\(part ?? "all") base=\(base)")
        refreshDocumentHeader(id)
        return editable.version
    }
}

private enum SavedImageDrop: Sendable {
    case saved(URL, String?)
    case failed(String)
}
