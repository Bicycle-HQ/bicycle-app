import Foundation
import Base
import KnowledgeBase

// Conversation islands: minting beside a parent, labelled edges, and streamed documents. Every write goes through `applyJournaled`/`applyUnjournaled`.

extension BoardCanvasCoordinator {

    // MARK: - Moving

    /// False for an id that is not an island.
    @discardableResult
    public func moveIsland(_ id: String, to origin: BoardPoint, cause: String) -> Bool {
        guard var object = document[id], object.kind == .island else { return false }
        guard object.frame.origin != origin else { return true }
        let from = object.frame
        object.frame.origin = origin
        guard case .applied = applyJournaled(
            CanvasWrite(op: .update(object), baseRevision: object.revision, author: .model)
        ) else { return false }
        Trace.line("island moved id=\(id) cause=\(cause) from=\(from) to=\(object.frame)")
        return true
    }

    // MARK: - Fitting to content

    /// Canvas units; past these the island scrolls.
    public static let contentFitMaxWidth: Double = 1_200
    public static let contentFitMaxHeight: Double = 1_400

    /// Grows an island to its page's reported size; height only grows. Skipped while presented,
    /// when zoom is far from 1, or once the person has moved or sized it.
    func fitIslandToContent(_ id: String, page: BoardSize, contentHeight: Double, figureWidth: Double) {
        guard var object = document[id], object.kind == .island, page.width > 0, page.height > 0 else { return }
        let skip: String?
        let scale = object.frame.width / page.width
        if object.author == .user {
            skip = "person sized it"
        } else if canvas.presentedIslandID == id {
            skip = "presented"
        } else if abs(scale - 1) > 0.12 {
            skip = "zoom \(String(format: "%.2f", 1 / scale))"
        } else {
            skip = nil
        }
        var frame = object.frame
        if figureWidth > page.width + 1 {
            frame.size.width = max(frame.width, min(Self.contentFitMaxWidth, (figureWidth * scale).rounded(.up)))
        }
        if frame.width == object.frame.width, contentHeight > page.height + 1 {
            let grown = frame.height + ((contentHeight - page.height) * scale).rounded(.up) + 8
            frame.size.height = max(frame.height, min(Self.contentFitMaxHeight, grown))
        }
        guard frame != object.frame else { return }
        if let skip {
            Trace.line("island fit skipped id=\(id) reason=\(skip) page=\(Int(page.width))x\(Int(page.height)) "
                       + "content=\(Int(contentHeight)) figure=\(Int(figureWidth))")
            return
        }
        let from = object.frame
        object.frame = frame
        guard case .applied = applyJournaled(
            CanvasWrite(op: .update(object), baseRevision: object.revision, author: .model)
        ) else { return }
        // A task adopting it right after its mint still sees it unmoved.
        if let minted = recentMints[id] { recentMints[id] = (frame, minted.at) }
        Trace.line("island fit id=\(id) from=\(Int(from.width))x\(Int(from.height)) "
                   + "to=\(Int(frame.width))x\(Int(frame.height)) page=\(Int(page.width))x\(Int(page.height)) "
                   + "content=\(Int(contentHeight)) figure=\(Int(figureWidth))")
        onIslandFittedToContent?(id)
    }

    // MARK: - Minting

    /// Journals before returning and never asks `host(for:)` for `id`: a host minted before its object exists stays miswired.
    @discardableResult
    public func mintIsland(
        id: String,
        type: String,
        title: String,
        document: IslandDocument?,
        parentIslandID: String?,
        size: BoardSize? = nil,
        cause: String = "other"
    ) -> ApplyResult {
        mintIsland(id: id, type: type, title: title, document: document, parentIslandID: parentIslandID,
                   size: size, editable: nil, cause: cause)
    }

    /// A separate overload with no default for `editable`, so the one above stays the `IslandSurface` witness.
    @discardableResult
    public func mintIsland(
        id: String,
        type: String,
        title: String,
        document: IslandDocument?,
        parentIslandID: String?,
        size: BoardSize? = nil,
        editable: EditableDocument?,
        cause: String = "other"
    ) -> ApplyResult {
        let parentFrame = parentIslandID.flatMap { self.document[$0]?.frame }
        // A task's island goes in the task's area; others stay in the conversation row.
        let frame = frameForNewIsland(
            id: id, type: type, size: size ?? NativeIslandCatalog.entry(for: type).defaultFrame.size,
            parent: parentFrame, parentIslandID: parentIslandID, document: document
        )

        var stampedDocument = document
        stampedDocument?.parentIslandID = parentIslandID

        let island = CanvasObject(
            id: id, kind: .island, frame: frame, label: title, author: .model,
            island: CanvasObject.IslandPayload(minimized: false, islandType: type, document: stampedDocument,
                                               editable: editable)
        )
        let result = applyJournaled(CanvasWrite(op: .create(island), baseRevision: nil, author: .model))
        if case .applied = result {
            noteMinted(id)
            Trace.line(
                "island minted id=\(id) type=\(type) parent=\(parentIslandID ?? "none") cause=\(cause) frame=\(frame)"
            )
        }
        return result
    }

    // MARK: - Document updates

    /// `journal: false` is the mid-stream write (no row per token); `journal: true` bumps
    /// `revision`. Returns `.applied(newRevision: -1)` when there is no document.
    @discardableResult
    public func updateDocument(
        islandID: String, journal: Bool, title: String? = nil, _ mutate: (inout IslandDocument) -> Void
    ) -> ApplyResult {
        guard var object = self.document[islandID], let existingDocument = object.island?.document else {
            return .applied(newRevision: -1)
        }

        var doc = existingDocument
        mutate(&doc)
        if journal { doc.revision += 1 }
        object.island?.document = doc
        if let pinned = pinnedIslandTitles[islandID] {
            object.label = pinned
        } else if let title, !title.isEmpty {
            object.label = title
        }

        let result: ApplyResult
        if journal {
            result = applyJournaled(CanvasWrite(op: .update(object), baseRevision: object.revision, author: .model))
            if case .applied = result {
                Trace.line(
                    "island document id=\(islandID) rev=\(doc.revision)"
                        + " bytes=\(doc.text.utf8.count) journaled=true"
                )
            }
        } else {
            result = applyUnjournaled(CanvasWrite(op: .update(object), baseRevision: object.revision, author: .model))
        }

        if case .applied = result, let host = hosts.existingHost(for: islandID) {
            host.send(.setDocument(text: doc.renderedText(islandTitle: object.label), streaming: doc.status == .streaming))
            host.send(.setScenarioValues(states: doc.scenarios))
        }
        return result
    }

    /// Does not bump the document's revision, so an author writing into it is not made stale. The title is pinned.
    @discardableResult
    public func setIslandTitle(islandID: String, _ title: String) -> ApplyResult {
        guard var object = self.document[islandID], object.kind == .island, !title.isEmpty else {
            return .applied(newRevision: -1)
        }
        pinnedIslandTitles[islandID] = title
        guard object.label != title else { return .applied(newRevision: object.revision) }
        object.label = title
        let result = applyJournaled(CanvasWrite(op: .update(object), baseRevision: object.revision, author: .model))
        if case .applied = result, let doc = object.island?.document, let host = hosts.existingHost(for: islandID) {
            host.send(.setDocument(text: doc.renderedText(islandTitle: title), streaming: doc.status == .streaming))
        }
        return result
    }

    /// Scenario interaction is state, not an authoring amendment, so the DSL and revision are untouched.
    @discardableResult
    public func updateScenario(
        islandID: String, statementID: String, schemaKey: String, values: [String: Double]
    ) -> ApplyResult {
        guard var object = document[islandID], var doc = object.island?.document,
              !statementID.isEmpty, statementID.utf8.count <= 1_024,
              !schemaKey.isEmpty, schemaKey.utf8.count <= 65_536,
              !values.isEmpty, values.count <= 64, values.keys.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1_024 }), values.values.allSatisfy(\.isFinite),
              doc.scenarios.count < 32 || doc.scenarios.contains(where: { $0.statementID == statementID })
        else { return .applied(newRevision: -1) }
        if let existing = doc.scenarios.first(where: { $0.statementID == statementID }),
           existing.schemaKey == schemaKey, existing.values == values { return .applied(newRevision: object.revision) }
        doc.scenarios.removeAll { $0.statementID == statementID }
        doc.scenarios.append(.init(statementID: statementID, schemaKey: schemaKey, values: values))
        object.island?.document = doc
        let result = applyJournaled(CanvasWrite(op: .update(object), baseRevision: object.revision, author: .user))
        return result
    }

    // MARK: - Conversation edges

    /// Characters, ellipsis included. About three wrapped lines at the 220pt pill width.
    public nonisolated static let maxEdgeLabelLength = 80

    private nonisolated static let minEdgeLabelSentence = 12

    /// Collapses whitespace, keeps the first sentence, caps at `maxEdgeLabelLength`. A terminator
    /// leaving fewer than `minEdgeLabelSentence` characters is skipped ("e.g. …").
    public nonisolated static func edgeLabel(for brief: String) -> String {
        let flat = brief.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !flat.isEmpty else { return "" }

        var sentence = flat
        var index = flat.startIndex
        while index < flat.endIndex,
              let terminator = flat[index...].firstIndex(where: { $0 == "." || $0 == "?" || $0 == "!" })
        {
            let after = flat.index(after: terminator)
            let endsSentence = after == flat.endIndex || flat[after] == " "
            if endsSentence, flat.distance(from: flat.startIndex, to: after) >= Self.minEdgeLabelSentence {
                sentence = String(flat[flat.startIndex..<after])
                break
            }
            index = after
        }

        guard sentence.count > Self.maxEdgeLabelLength else { return sentence }
        let head = sentence.prefix(Self.maxEdgeLabelLength - 1)
        let cut = head.lastIndex(of: " ").map { head[head.startIndex..<$0] } ?? head
        return cut.trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Id is `edge-<from>-<to>`; re-adding the same pair is `.stale`, so check `conversationEdges()` first. The label is shortened before journaling.
    @discardableResult
    public func addConversationEdge(from: String, to: String, label: String) -> ApplyResult {
        let id = "edge-\(from)-\(to)"
        let shortened = Self.edgeLabel(for: label)
        let edge = CanvasObject(
            id: id, kind: .edge, frame: .zero, author: .model,
            edge: CanvasObject.EdgePayload(from: from, to: to, edgeLabel: shortened)
        )
        let result = applyJournaled(CanvasWrite(op: .create(edge), baseRevision: nil, author: .model))
        if case .applied = result {
            Trace.line("island edge \(from) -> \(to) label=\(shortened)")
        }
        return result
    }

    // MARK: - Minimize

    /// No-op when already in the requested state.
    @discardableResult
    public func setMinimized(islandID: String, _ minimized: Bool) -> ApplyResult {
        guard var object = self.document[islandID], var payload = object.island else {
            return .applied(newRevision: -1)
        }
        guard payload.minimized != minimized else { return .applied(newRevision: object.revision) }
        payload.minimized = minimized
        object.island = payload
        return applyJournaled(CanvasWrite(op: .update(object), baseRevision: object.revision, author: .model))
    }

    // MARK: - Removal

    /// Default islands may not be removed: `mintMissingDefaults()` would replace them with a blank one at the next open.
    public func canRemoveIsland(_ islandID: String) -> Bool {
        guard let object = document[islandID], object.kind == .island else { return false }
        let type = object.island?.islandType ?? NativeIslandCatalog.excalidraw.type
        return !NativeIslandCatalog.entry(for: type).mintedByDefault
    }

    /// Deletes its edges, then the island (journaled), then frees the host. Child islands stay,
    /// orphaned. A default island or unknown id writes nothing.
    @discardableResult
    public func removeIsland(islandID: String) -> ApplyResult {
        guard canRemoveIsland(islandID), let object = document[islandID] else {
            return .applied(newRevision: -1)
        }
        // Read before the delete: the descriptor goes with the object.
        let removedPreview = previewDescriptor(for: islandID)

        for edge in document.objects.values
            .filter({ $0.kind == .edge && ($0.edge?.from == islandID || $0.edge?.to == islandID) })
            .sorted(by: { $0.id < $1.id })
        {
            _ = applyJournaled(
                CanvasWrite(op: .delete(id: edge.id), baseRevision: edge.revision, author: .user)
            )
        }

        let result = applyJournaled(
            CanvasWrite(op: .delete(id: islandID), baseRevision: object.revision, author: .user)
        )
        guard case .applied = result else { return result }

        hosts.remove(islandID: islandID)
        if writingFocus == islandID { setWritingFocus(nil) }
        if editableCaret?.surface == islandID { editableCaret = nil }
        if editableHighlight?.address.surface == islandID { editableHighlight = nil }
        if canvas.focusedIslandID == islandID { canvas.unfocus("focused island deleted") }
        // The voice agent must not mention an island that is gone.
        workingMemory?.remove(boardID: boardID, id: PainterMemoryEntry.id(islandID: islandID))
        Trace.line("island removed id=\(islandID) type=\(object.island?.islandType ?? "?")")
        if let removedPreview { onPreviewRemoved?(islandID, removedPreview.taskID) }
        return result
    }

    // MARK: - Queries

    public func conversationEdges() -> [CanvasObject] {
        document.objects.values
            .filter { CanvasSummary.isConversationEdge($0, in: document) }
            .sorted { $0.id < $1.id }
    }

    /// Sorted by position (minX, minY, id): revision order is not creation order.
    public func conversationIslands() -> [CanvasObject] {
        document.objects.values
            .filter { $0.kind == .island && $0.island?.islandType == "openui" }
            .sorted { lhs, rhs in
                if lhs.frame.minX != rhs.frame.minX { return lhs.frame.minX < rhs.frame.minX }
                if lhs.frame.minY != rhs.frame.minY { return lhs.frame.minY < rhs.frame.minY }
                return lhs.id < rhs.id
            }
    }

    /// An edge claims two islands are related. Parent is the clicked island, else none; focus does
    /// not count.
    public func parentForNewWorkingIsland(clickedIslandID: String?) -> (parent: String?, rule: IslandParentRule) {
        if let clicked = clickedIslandID, isConversationIsland(clicked) {
            return (clicked, .click)
        }
        return (nil, .none)
    }

    private func isConversationIsland(_ islandID: String) -> Bool {
        document[islandID]?.island?.islandType == "openui"
    }
}
