import Base
import Foundation
import KnowledgeBase
import Compose
import Runtime
import Stage

// A held source's `SourceRecord` is kept per board and its chunks go into the hybrid index so `recall` reaches them.

extension AppModel {

    nonisolated static let sourceIndexCap = 400

    nonisolated static func documentRecord(ref: String, title: String?, text: String, textPath: String?,
                                           passOne: String) -> (SourceRecord, Int) {
        DocumentText.record(ref: ref, title: title, text: text, textPath: textPath, passOne: passOne)
    }

    func holdSourceRecord(_ record: SourceRecord, ms: Int, boardID: UUID) {
        SourceRecordStore.shared.set(record, board: boardID)
        Trace.line("source record built id=\(record.id) kind=\(record.data.kind.rawValue) \(record.countsLine)"
                   + " authors=\(record.data.authors.count) ms=\(ms) board=\(boardID.uuidString.prefix(8))")
        indexSourceRecord(record, boardID: boardID)
    }

    func indexSourceRecord(_ record: SourceRecord, boardID: UUID) {
        guard let index = boardRetrieval?.index else {
            Trace.line("source indexed board=\(boardID.uuidString.prefix(8)) chunks=0 lane=none reason=no index")
            return
        }
        let chunks = record.data.chunks.prefix(Self.sourceIndexCap)
        for (offset, chunk) in chunks.enumerated() {
            let unit = record.unit(chunk.unit)
            index.upsert(BoardRetrievalSource(boardID: boardID, sourceID: "source-record:\(record.id)#\(offset)",
                                              kind: .source, provenance: record.data.ref,
                                              title: record.data.title + (unit.map { " · " + $0.label } ?? ""),
                                              locator: unit?.label ?? "", text: chunk.text))
        }
        Trace.line("source indexed board=\(boardID.uuidString.prefix(8)) chunks=\(chunks.count) lane=fts+embed")
    }
}

// MARK: Staged source plans (show-unit, source answer)

extension AppModel {

    /// Staging hands every plan that shows a unit of the held source, or answers from one of its sections, to the app.
    func installSourceTurnHook() {
        SourceTurnHook.shared.set { [weak self] boardID, plan in
            await MainActor.run { self?.sourceTurnStaged(boardID: boardID, plan: plan) }
        }
        SourceAnswerWriterHook.shared.set { [weak self] system, message in
            guard let made = await self?.sourceAnswerCall() else {
                throw NSError(domain: "SourceAnswer", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "no route for the source answer"])
            }
            return (made.model, try await made.call(system, message))
        }
    }

    func sourceAnswerCall() async -> (model: String, call: SourceDeepRead.Call)? {
        await LiveSourceDeepReadCall.make(board: selectedBoard,
                                         purpose: BicycleCloudModels.Purpose.sourceAnswer)
    }

    /// The staged plan's unit and answer section, written by the shared
    /// `SourceTurnWriter`.
    func sourceTurnStaged(boardID: UUID, plan: Decide.TurnPlan) {
        SourceTurnWriter.staged(boardID: boardID, plan: plan, registry: canvasRegistry)
    }
}
