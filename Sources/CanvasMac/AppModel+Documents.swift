import Base
import Foundation
import Perceive
import Runtime
import Stage
import Work

// A link is a document only when `DocumentReader.article` says so; any other link changes nothing.

extension AppModel {

    static let documentPasteExcerpt = 3_000
    static let articleTurnWait: Duration = DocumentText.pasteTurnWait

    struct ArticleRead {
        var boardID: UUID
        var turnHeld = false
    }

    /// Main actor only.
    static var articleReads: [UUID: ArticleRead] = [:]

    func addDocument(at url: URL, boardID: UUID) {
        let ref = url.path
        let store = DocumentSourceStore.shared
        let previous = store.document(board: boardID)
        store.set(DocumentSource(ref: ref, kind: "paper", title: url.deletingPathExtension().lastPathComponent,
                                 reading: true), board: boardID)
        setReadSubject(ref: ref, boardID: boardID)
        let id = UUID().uuidString.lowercased()
        let started = Date()
        // Read beside the text, so the text's turn does not wait for them.
        readDocumentFigures(ref: ref, id: id, boardID: boardID) { (DocumentFigures.pdf(at: url), "pdf") }
        Task { @MainActor [weak self] in
            let read = await Task.detached(priority: .userInitiated)
                { () -> (DocumentReader.Read, String?, String, Int, (SourceRecord, Int))? in
                guard let read = DocumentReader.pdf(at: url) else { return nil }
                let kept = DocumentReader.kept(read.text)
                let path = DocumentReader.save(kept, id: id, boardID: boardID)?.path
                let passOne = DocumentReader.passOne(title: read.title, text: kept)
                let record = AppModel.documentRecord(ref: ref, title: read.title, text: kept, textPath: path,
                                                     passOne: passOne)
                return (read, path, passOne, kept.count, record)
            }.value
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            guard let self else { return }
            guard let (read, path, passOne, kept, record) = read else {
                Trace.line("document: pdf unreadable file=\(url.lastPathComponent) ms=\(ms)")
                store.restore(previous, replacing: ref, board: boardID)
                self.showRefusal("Couldn’t read the text of that PDF.")
                return
            }
            // A newer PDF is the one in play: this one sends no turn.
            guard store.finish(ref: ref, board: boardID, title: read.title, textPath: path, passOne: passOne,
                               characters: kept) else {
                Trace.line("document: pdf read but replaced file=\(url.lastPathComponent) ms=\(ms)")
                if let path { try? FileManager.default.removeItem(atPath: path) }
                return
            }
            if let old = previous?.textPath, previous?.ref != ref { try? FileManager.default.removeItem(atPath: old) }
            if previous?.ref != ref { DocumentSourceStore.removeFigures(previous?.figures) }
            self.holdSourceRecord(record.0, ms: record.1, boardID: boardID)
            Trace.line("document: pdf read file=\(url.lastPathComponent) chars=\(read.text.count) kept=\(kept)"
                       + " pass1=\(passOne.count) saved=\(path != nil) ms=\(ms)")
            let words = read.text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
            let title = read.title ?? url.deletingPathExtension().lastPathComponent
            let excerpt = passOne.count > Self.documentPasteExcerpt
                ? String(passOne.prefix(Self.documentPasteExcerpt)) + "\n…" : passOne
            let text = "PDF document \"\(title)\" (\(url.lastPathComponent)), \(words) words, at \(ref)."
                + (path.map { " Its full text is saved at \($0)." } ?? "") + "\n\n" + excerpt
            self.pasteIntake.addDocument(PastedItem(kind: .text, text: text), boardID: boardID)
        }
    }

    /// Nothing changes on the board until `DocumentReader.article` says it is a document.
    func startReadingArticle(_ item: PastedItem, boardID: UUID) {
        guard let trust = try? PreviewTrust.forUserEnteredURL(item.text), trust != .local,
              let url = try? trust.validatedURL(item.text), pastedLinkRouter.handler(for: url) == nil,
              PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.documentSubject) != nil else { return }
        let ref = item.text
        let pasteID = item.id
        let id = item.id.uuidString.lowercased()
        let started = Date()
        Self.articleReads[pasteID] = ArticleRead(boardID: boardID)
        Task { @MainActor [weak self] in
            let made = await Task.detached(priority: .userInitiated)
                { () -> (DocumentSource, (SourceRecord, Int), DocumentReader.Read)? in
                guard let read = await DocumentReader.article(at: url) else { return nil }
                let kept = DocumentReader.kept(read.text)
                let path = DocumentReader.save(kept, id: id, boardID: boardID)?.path
                let passOne = DocumentReader.passOne(title: read.title, text: kept)
                let record = AppModel.documentRecord(ref: ref, title: read.title, text: kept, textPath: path,
                                                     passOne: passOne)
                return (DocumentSource(ref: ref, kind: "article", title: read.title, textPath: path,
                                       passOne: passOne, characters: kept.count), record, read)
            }.value
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            guard let self else { return }
            let read = made?.0
            if let read, let record = made?.1, let fetched = made?.2 {
                DocumentSourceStore.shared.set(read, board: boardID)
                self.readDocumentFigures(ref: ref, id: id, boardID: boardID) {
                    await DocumentFigures.article(at: url, read: fetched)
                }
                self.holdSourceRecord(record.0, ms: record.1, boardID: boardID)
                self.setReadSubject(ref: ref, boardID: boardID)
                Trace.line("document: article read url=\(ref) kept=\(read.characters) pass1=\(read.passOne.count)"
                           + " saved=\(read.textPath != nil) ms=\(ms)")
                // Pass 1 becomes the paste's content, which the voice and Jev read, ahead of the page.
                if !read.passOne.isEmpty {
                    let store = PastedContentStore.shared
                    store.expect(.host, islandID: item.islandID)
                    store.finish(.host, islandID: item.islandID,
                                 .read(title: read.title ?? "", text: read.passOne,
                                       via: PastedContent.documentVia(characters: read.characters)))
                    Trace.line("document: paste content set from the document reader island=\(item.islandID)"
                               + " title=\"\(read.title ?? "none")\" pass1=\(read.passOne.count) read=\(read.characters)")
                }
            } else {
                Trace.line("document: link is not a document url=\(ref) ms=\(ms)")
            }
            self.articleReadEnded(pasteID, item: item)
        }
    }

    /// Figures are found off the main actor and attached only if the document is still in play.
    func readDocumentFigures(ref: String, id: String, boardID: UUID,
                             extract: @escaping @Sendable () async -> (found: [DocumentFigures.Found], via: String)) {
        DocumentSourceStore.shared.figuresStarted(board: boardID)
        Task.detached(priority: .utility) {
            let started = Date()
            let (found, via) = await extract()
            let store = DocumentSourceStore.shared
            defer { store.figuresEnded(board: boardID) }
            let figures = store.figuresFolder(board: boardID, id: id).map { DocumentFigures.save(found, in: $0) } ?? []
            let attached = !figures.isEmpty && store.attachFigures(figures, ref: ref, board: boardID)
            if !figures.isEmpty, !attached { DocumentSourceStore.removeFigures(figures) }
            Trace.line("source figures extracted source=\(ref) count=\(figures.count) via=\(via)"
                       + " ms=\(Int(Date().timeIntervalSince(started) * 1000))"
                       + (figures.isEmpty || attached ? "" : " kept=no reason=source replaced"))
        }
    }

    func holdsPasteTurn(_ item: PastedItem, boardID: UUID) -> Bool {
        guard Self.articleReads[item.id] != nil else { return false }
        Self.articleReads[item.id]?.turnHeld = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.articleTurnWait)
            guard let self, Self.articleReads[item.id]?.turnHeld == true else { return }
            Trace.line("document: link turn sent before its read ended url=\(item.text)")
            self.sendHeldPasteTurn(item, boardID: boardID)
        }
        return true
    }

    private func articleReadEnded(_ pasteID: UUID, item: PastedItem) {
        guard let held = Self.articleReads[pasteID] else { return }
        if held.turnHeld {
            sendHeldPasteTurn(item, boardID: held.boardID)
        } else {
            Self.articleReads[pasteID] = nil
        }
    }

    private func sendHeldPasteTurn(_ item: PastedItem, boardID: UUID) {
        Self.articleReads[item.id] = nil
        guard isTalking(boardID: boardID) else { return }
        Task { await self.sendUserTurn(PasteIntake.turnText(for: item), context: item.text) }
    }

    /// The document becomes the board's subject unless another skill holds the board.
    func setReadSubject(ref: String, boardID: UUID) {
        let skills = PresentationSkillRegistry.shared
        guard let skill = skills.skill(forSubject: PresentationSkill.documentSubject) else {
            Trace.line("document: no subject reason=no skill for a document")
            return
        }
        let context = skills.boardContext(boardID)
        if context == nil { skills.setBoardContext(skill, plan: nil, board: boardID) }
        if context == nil || context?.skill.id == skill.id {
            skills.setSubject(PresentationSkill.subjectKey(document: ref), board: boardID)
        }
    }

    /// Only when the model sees images; image-blind models read the captions.
    static func quickSourceFigure(boardID: UUID) -> VoiceImage? {
        guard let document = DocumentSourceStore.shared.document(board: boardID) else { return nil }
        guard let figure = document.methodFigure else {
            Trace.line("source figures attached run=quick count=0 reason="
                       + (DocumentSourceStore.shared.figuresPending(board: boardID) ? "still extracting" : "none extracted"))
            return nil
        }
        let settings = AppSettings.current
        let sees = VoiceImageModels.voiceSeesImages(onBicycleCloud: settings.usesBicycleVoice,
                                                    bicycleDeclares: BicycleVoiceCapabilities.declaredVoiceImages,
                                                    list: settings.voiceImageModels, model: settings.voiceModelID)
        guard sees else {
            Trace.line("source figures attached run=quick count=0 reason=model does not see images"
                       + " figures=\(document.figures?.count ?? 0)")
            return nil
        }
        guard let image = VoiceImage.downscaled(fileAt: figure.path) else {
            Trace.line("source figures attached run=quick count=0 reason=unreadable file=\(figure.path)")
            return nil
        }
        Trace.line("source figures attached run=quick count=1 figure=\"\(figure.label)\""
                   + " reason=\(document.methodFigureReason) of=\(document.figures?.count ?? 0)")
        let where_ = figure.location.isEmpty ? "" : " (\(figure.location))"
        return VoiceImage(path: image.path, mediaType: image.mediaType, base64: image.base64,
                          caption: "\(figure.label) of the source\(where_), saved at \(figure.path): \(figure.caption)")
    }

    func documentPassOne(boardID: UUID) -> String? {
        if let record = SourceRecordStore.shared.record(board: boardID) {
            // The whole source when it fits the author lane's budget, else whole units.
            let material = record.material(for: nil, lane: .author)
            AppModel.trace("quick source record id=\(record.id) \(material.traceLine)")
            return material.text
        }
        guard let document = DocumentSourceStore.shared.document(board: boardID), !document.passOne.isEmpty else {
            return nil
        }
        return "SOURCE (pass 1 of \(document.ref), read for the quick answer):\n" + document.passOne
    }

}
