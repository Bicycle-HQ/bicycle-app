import AppKit
import Foundation
import Base
import KnowledgeBase
import Compose
import Runtime
import Stage
import VoiceTurn
import Work

extension AppModel {
    /// `verbIsChosen`: Send keeps `verb` even when the board's harness differs, and the route line is not said.
    /// The doc shows the agent brief, and Send sends the doc as it stands.
    func presentEditableBrief(session: AgentSession, confirmed: ConfirmedBrief, verb: LookupVerb,
                              verbIsChosen: Bool = false, title shownTitle: String? = nil) -> Bool {
        let op = confirmed.operationID?.uuidString ?? "none"
        guard let boardID = manager.conversationScope(for: session).boardID else {
            Trace.line("brief not drafted op=\(op): no board for session")
            return false
        }
        guard let canvas = canvasRegistry.coordinator(for: boardID) else {
            Trace.line("brief not drafted op=\(op) board=\(boardID.uuidString.prefix(8)): no canvas coordinator")
            return false
        }
        let record = confirmed.operationID.flatMap(TurnRecords.record(for:))
        // Repeated delivery of one turn reveals its draft instead of minting another.
        if let existing = briefOrigins.first(where: {
            $0.value.1.operationID != nil && $0.value.1.operationID == confirmed.operationID
        }), canvas.editableDocument(existing.key) != nil {
            if TurnRecord.movesView(record, to: existing.key) { _ = canvas.showRequested(Address(surface: existing.key)) }
            Trace.line("brief existing draft revealed surface=\(existing.key) op=\(op)")
            return true
        }
        // The person said the content comes next: sections open empty.
        let opensEmpty = confirmed.review?.opensEmpty == true
        let title = opensEmpty ? "New brief"
            : shownTitle ?? confirmed.brief.split(whereSeparator: \.isWhitespace).prefix(7).joined(separator: " ")
        let blocks = EditableDocument.seeded(kind: .brief, title: title).blocks
        let id = canvas.mintEditable(kind: .brief, title: title, blocks: blocks,
                                     parentIslandID: confirmed.originIslandID, cause: "dispatch draft")
        briefOrigins[id] = (session, confirmed, verb)
        if verbIsChosen { briefChosenVerbs.insert(id) }
        canvas.setBriefOrigin(id, EditableBriefOrigin(kind: confirmed.kind,
                             route: confirmed.backgroundRoute, parent: confirmed.originIslandID,
                             subject: confirmed.subjectIslandID, subjectBlock: confirmed.subjectBlockID,
                             request: confirmed.operationID, boardTask: confirmed.boardTaskID,
                             notepadOutput: confirmed.notepadOutput ? true : nil,
                             iterations: confirmed.iterations > 1 ? confirmed.iterations : nil))
        canvas.setWritingFocus(id)
        let moves = TurnRecord.movesView(record, to: id)
        if moves { _ = canvas.showRequested(Address(surface: id)) }
        Trace.line("brief drafted surface=\(id) moves_view=\(moves) op=\(op)")
        // The brief is already built; it lands unless the person typed first.
        if let text = confirmed.agentBrief {
            _ = canvas.replaceBlocks(id, with: EditableBlock.split(text, keeping: blocks[0].id), by: .agent("brief"))
            canvas.refreshDocumentHeader(id)
        }
        return true
    }

    func approveFocusedBrief(for session: AgentSession) -> Bool {
        guard let boardID = manager.conversationScope(for: session).boardID,
              let canvas = canvasRegistry.coordinator(for: boardID), let id = canvas.writingFocus,
              let doc = canvas.editableDocument(id), DocumentKinds.shipped.kind(doc.kindID)?.send != nil,
              doc.sent == nil || doc.changedSinceSent else { return false }
        canvas.requestDocumentAction(id, action: "send")
        return true
    }

    func performBriefAction(_ id: SurfaceID, action: String, boardID: UUID) {
        guard let canvas = canvasRegistry.coordinator(for: boardID), let doc = canvas.editableDocument(id) else { return }
        if action == Notepad.sendAction {
            sendNotepadToAgent(id, boardID: boardID)
            return
        }
        if action == BoardCanvasCoordinator.approveDesignAction {
            sendBrainstormClick(LoopClick.approveWords, docID: id, boardID: boardID)
            return
        }
        if action == BoardCanvasCoordinator.buildDesignAction {
            sendBrainstormClick(LoopClick.buildWords, docID: id, boardID: boardID)
            return
        }
        if action == "discardChanges", let sent = doc.sent {
            _ = canvas.replaceBlocks(id, with: EditableBlock.split(sent.markdown, keeping: doc.blocks.first?.id ?? EditableBlock.newID()), by: .localPerson)
            canvas.refreshDocumentHeader(id)
            return
        }
        guard action == "send" || action == "sendChanges", !sendingBriefs.contains(id),
              DocumentKinds.shipped.kind(doc.kindID)?.send != nil else { return }
        let markdown = doc.markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard doc.blocks.contains(where: { $0.kind != .heading && !$0.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            canvas.hosts.existingHost(for: id)?.send(.setStatus("Add a task before sending"))
            return
        }
        if let sent = doc.sent {
            guard doc.changedSinceSent else { return }
            let message = "The person updated the brief from v\(sent.version) to v\(doc.version). Changes:\n\(Self.briefDiff(from: sent.markdown, to: markdown))\n\nUse this full replacement brief for the same task:\n\n\(markdown)"
            let outcome = manager.lookups.send(.refine(message, by: WorkTask.person), to: sent.taskID)
            guard outcome != .noOpenTask else {
                canvas.hosts.existingHost(for: id)?.send(.setStatus("This task is closed. Create a new brief to start new work."))
                return
            }
            canvas.setSent(id, SentRecord(version: doc.version, markdown: markdown, taskID: sent.taskID, runID: sent.runID))
            switch outcome {
            case .queued: canvas.hosts.existingHost(for: id)?.send(.setStatus("Changes queued for the same agent"))
            default: canvas.hosts.existingHost(for: id)?.send(.setStatus("Changes sent to the same task"))
            }
            return
        }
        let origin = briefOrigins[id]
        guard let board = manager.boards.first(where: { $0.id == boardID }),
              let session = origin?.0 ?? manager.session(for: board),
              let confirmed = ConfirmedBrief.reviewed(markdown: markdown, original: origin?.1,
                                                      persisted: doc.dispatchOrigin) else {
            Trace.line("brief send unavailable id=\(id) board=\(boardID)")
            canvas.hosts.existingHost(for: id)?.send(.setStatus("Could not send: open this board’s agent session and try again."))
            return
        }
        Trace.line("brief send requested id=\(id) version=\(doc.version) op=\(confirmed.operationID?.uuidString ?? "none")")
        sendingBriefs.insert(id)
        canvas.hosts.existingHost(for: id)?.send(.setStatus("Starting agent…"))
        canvas.hosts.existingHost(for: id)?.send(.setActions([]))
        do {
            let disposition = try dispatchService.dispatch(session: session, confirmed: confirmed,
                                                           verb: origin?.2 ?? manager.lookupVerb(forSessionID: session.sessionID) ?? HarnessRegistry.current.defaultID,
                                                           verbIsChosen: origin != nil && briefChosenVerbs.contains(id),
                                                           handOffSaid: briefChosenVerbs.contains(id))
            if disposition != .sent {
                sendingBriefs.remove(id)
                canvas.refreshDocumentHeader(id)
                return
            }
        } catch {
            sendingBriefs.remove(id)
            canvas.refreshDocumentHeader(id)
            canvas.hosts.existingHost(for: id)?.send(.setStatus("Could not start agent: \(error.localizedDescription)"))
            return
        }
        Task { [weak self, weak canvas] in
            guard let self, let canvas else { return }
            defer { self.sendingBriefs.remove(id) }
            // Route resolution is asynchronous: record Sent only after the real run exists, so a refused launch cannot look successful.
            for _ in 0..<300 {
                if let run = self.manager.lookups.runs.first(where: { $0.taskID == confirmed.operationID }) {
                    if case let .failed(reason) = run.state {
                        canvas.refreshDocumentHeader(id)
                        canvas.hosts.existingHost(for: id)?.send(.setStatus("Could not start agent: \(reason)"))
                    } else {
                        canvas.setSent(id, SentRecord(version: doc.version, markdown: markdown, taskID: run.taskID, runID: run.id))
                    }
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            canvas.refreshDocumentHeader(id)
            canvas.hosts.existingHost(for: id)?.send(.setStatus("Agent has not started. Check Activity or the route question before retrying."))
        }
    }

    /// Clicks are turns: the button's words go to the conversation or the typed-turn lane, as an island click does.
    func sendNotepadToAgent(_ id: SurfaceID, boardID: UUID) {
        guard let canvas = canvasRegistry.coordinator(for: boardID), let doc = canvas.editableDocument(id) else { return }
        guard doc.blocks.contains(where: {
            $0.kind != .heading && !$0.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else {
            canvas.hosts.existingHost(for: id)?.send(.setStatus("Write something in the notepad first"))
            return
        }
        Trace.line("notepad send requested id=\(id) version=\(doc.version)")
        let words = Notepad.sendTurnWords
        Task { [weak self, weak canvas] in
            guard let self else { return }
            let session = self.manager.boards.first { $0.id == boardID }.flatMap { self.manager.session(for: $0) }
            if await self.voice.sendClick(words, originIslandID: id, session: session) { return }
            Trace.line("notepad send not put: no conversation or typed-turn lane id=\(id)")
            canvas?.hosts.existingHost(for: id)?.send(.setStatus("Could not send: start Talk or open this board’s agent session."))
        }
    }

    @discardableResult
    func revealBrief(for run: WorkRun, boardID: UUID) -> (id: SurfaceID, minted: Bool)? {
        guard let canvas = canvasRegistry.coordinator(for: boardID) else { return nil }
        let existing = canvas.document.objects.values.first { $0.island?.editable?.sent?.taskID == run.taskID }
        let id: SurfaceID
        if let existing { id = existing.id }
        else {
            let markdown = run.deliveredBrief ?? run.brief
            id = canvas.mintEditable(kind: .brief, title: "Brief: " + run.brief.split(whereSeparator: \.isWhitespace).prefix(6).joined(separator: " "),
                                     blocks: EditableBlock.split(markdown, keeping: EditableBlock.newID()), cause: "activity brief")
            canvas.setSent(id, SentRecord(version: 1, markdown: markdown, taskID: run.taskID, runID: run.id))
        }
        _ = canvas.setMinimized(islandID: id, false)
        canvas.setWritingFocus(id)
        canvas.canvas.reveal(id)
        return (id, existing == nil)
    }

    /// Moves the view to the run's live working island, built from its recorded events when missing.
    func showRun(_ run: WorkRun) {
        guard let boardID = run.scope.boardID, let canvas = canvasRegistry.coordinator(for: boardID) else { return }
        let latest = manager.lookups.runs.first { $0.id == run.id } ?? run
        let islandID = WorkingIslandDriver.islandID(for: latest)
        let built = canvas.document[islandID] == nil
        if built { workingIslands.showOnDemand(latest) }
        // Show is the person's choice: it takes over a presented island instead of waiting behind it.
        let presented = canvas.canvas.presentedIslandID != nil
        if presented {
            _ = canvas.presentIsland(islandID)
        } else {
            // Revealing a minimized island would centre the camera on a title bar.
            _ = canvas.setMinimized(islandID: islandID, false)
            canvas.canvas.reveal(islandID)
        }
        Self.trace("show run run=\(run.id.uuidString.lowercased().prefix(8)) island=\(islandID) built=\(built)"
                   + " presented=\(presented)")
    }

    /// The run an island presents: the agent run card's work, the run filling a quick island, else the newest run
    /// whose working island it is (a skill card's latest phase).
    func presentedRun(islandID: String, boardID: UUID) -> WorkRun? {
        let runs = manager.lookups.runs
        if let session = AgentRunStore.shared.session(board: boardID), session.islandID == islandID {
            return AgentRunStore.shared.work(of: session)
        }
        if let id = TurnRecords.runFilling(quickIsland: islandID) { return runs.last { $0.id == id } }
        return runs.last { WorkRun.workingIslandID(for: $0) == islandID }
    }

    private static let briefRequestWords: Set<String> = [
        "show", "see", "open", "brief", "briefs", "dispatch", "agent", "sent", "last", "latest",
        "background", "task", "running", "current", "one", "again", "look", "let", "give",
        "bring", "up", "go", "back", "take", "focus", "put", "scroll", "move",
    ]

    private static func spokenTitle(_ title: String) -> String {
        let bare = title.hasPrefix("Brief: ") ? String(title.dropFirst("Brief: ".count)) : title
        return bare.split(whereSeparator: \.isWhitespace).prefix(6).joined(separator: " ")
    }

    /// Matches by shared meaningful words; a topic nothing matches opens nothing. `line` is said instead of "Here's the brief.".
    func openRequestedBrief(_ words: String, boardID: UUID) -> (shown: SurfaceID?, line: String?) {
        guard let canvas = canvasRegistry.coordinator(for: boardID) else { return (nil, nil) }
        let terms = BoardRetrievalPrefetch.contentWords(words).subtracting(Self.briefRequestWords)
        let runs = manager.lookups.runs.filter { $0.scope.boardID == boardID }.sorted { $0.startedAt > $1.startedAt }
        let briefs = canvas.document.objects.values.filter { $0.island?.editable?.kindID == DocumentKind.brief.id }
        let trace = { (result: String) in
            Trace.line("brief open request words=\"\(words)\" result=\(result)")
        }
        func shared(_ text: String) -> Int { terms.intersection(BoardRetrievalPrefetch.contentWords(text)).count }
        func title(_ id: SurfaceID) -> String { Self.spokenTitle(canvas.document[id]?.island?.editable?.title ?? "") }
        func island(of run: WorkRun) -> SurfaceID? {
            briefs.first { $0.island?.editable?.sent?.taskID == run.taskID }?.id
        }
        // Not minimized and centred in view: showing it would move nothing.
        func isOpen(_ id: SurfaceID) -> Bool {
            canvas.document[id]?.island?.minimized == false && canvas.canvas.isCentredInView(id)
        }
        func alreadyOpen(_ id: SurfaceID) -> (shown: SurfaceID?, line: String?) {
            trace("alreadyOpen")
            return (id, Decide.Line.briefAlreadyOpen(title(id)))
        }
        func reveal(_ run: WorkRun, _ result: String) -> (shown: SurfaceID?, line: String?)? {
            if let id = island(of: run), isOpen(id) { return alreadyOpen(id) }
            guard let shown = revealBrief(for: run, boardID: boardID) else { return nil }
            trace(shown.minted ? "minted" : result)
            return (shown.id, nil)
        }
        func present(_ id: SurfaceID, _ result: String) -> (shown: SurfaceID?, line: String?) {
            if isOpen(id) { return alreadyOpen(id) }
            _ = canvas.setMinimized(islandID: id, false)
            canvas.setWritingFocus(id)
            _ = canvas.showRequested(Address(surface: id))
            trace(result)
            return (id, nil)
        }
        let focused = canvas.writingFocus.flatMap { focus in briefs.first { $0.id == focus }?.id }

        if !terms.isEmpty {
            var bestRun: (run: WorkRun, shared: Int)?
            for run in runs where shared(run.brief) > (bestRun?.shared ?? 0) { bestRun = (run, shared(run.brief)) }
            var bestBrief: (id: SurfaceID, shared: Int)?
            for brief in briefs {
                let count = shared(brief.island?.editable?.title ?? "")
                if count > (bestBrief?.shared ?? 0) { bestBrief = (brief.id, count) }
            }
            // On a tie the run wins.
            if let bestRun, bestRun.shared >= (bestBrief?.shared ?? 0), let shown = reveal(bestRun.run, "matched") {
                return shown
            }
            if let bestBrief { return present(bestBrief.id, "matched") }
            // A topic nothing matches: name the likely brief, but open nothing.
            let topicWords = words.split(whereSeparator: \.isWhitespace)
                .map { $0.trimmingCharacters(in: .punctuationCharacters) }
                .filter { terms.contains($0.lowercased()) }
            let topic = topicWords.isEmpty ? terms.sorted().joined(separator: " ") : topicWords.joined(separator: " ")
            let other = focused ?? runs.lazy.compactMap(island(of:)).first ?? briefs.first?.id
            trace("nomatch")
            return (nil, Decide.Line.noBriefFor(topic, other: other.map(title), focused: other != nil && other == focused))
        }

        if let id = focused ?? (briefs.count == 1 ? briefs.first?.id : nil) {
            return present(id, "focused")
        }
        if let latest = runs.first, let shown = reveal(latest, "latest") { return shown }
        if let id = briefs.first?.id { return present(id, "latest") }
        trace("none")
        return (nil, nil)
    }

    func notifyBriefUndo(_ id: SurfaceID, version: Int, boardID: UUID) {
        guard let canvas = canvasRegistry.coordinator(for: boardID), let doc = canvas.editableDocument(id),
              let sent = doc.sent, version <= sent.version else { return }
        _ = manager.lookups.send(.refine("The person undid a brief edit. The current brief is now:\n\n" + doc.markdown,
                                        by: WorkTask.person), to: sent.taskID)
        canvas.refreshDocumentHeader(id)
    }

    private static func briefDiff(from old: String, to new: String) -> String {
        let before = old.components(separatedBy: "\n")
        let after = new.components(separatedBy: "\n")
        var prefix = 0
        while prefix < min(before.count, after.count), before[prefix] == after[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(before.count, after.count) - prefix,
              before[before.count - suffix - 1] == after[after.count - suffix - 1] { suffix += 1 }
        return (before[prefix..<(before.count - suffix)].map { "- " + $0 }
              + after[prefix..<(after.count - suffix)].map { "+ " + $0 }).joined(separator: "\n")
    }

}
