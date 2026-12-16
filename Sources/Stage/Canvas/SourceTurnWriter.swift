import Foundation
import Base

// Staged plans that show a unit of the board's held source, or answer from its sections, are
// written on the island straight from the record. In Stage because it writes through
// `BoardCanvasCoordinator`.

@MainActor
public enum SourceTurnWriter {
    /// The units already written on an island, so a plan staged in several
    /// versions writes each once.
    public static var unitsShown: Set<String> = []
    public static var answersWritten: Set<String> = []

    /// `SourceTurnHook`'s handler: the plan's unit to show and its answer
    /// section to write.
    public static func staged(boardID: UUID, plan: Decide.TurnPlan, registry: CanvasCoordinatorRegistry) {
        if let show = plan.showsSourceUnit { writeUnit(show, boardID: boardID, registry: registry) }
        if let answer = plan.sourceAnswer, answer.island != nil, answer.section != nil,
           SourceAnswerWriterHook.shared.current != nil {
            writeAnswer(answer, boardID: boardID, registry: registry)
        }
    }

    /// Asks for the reveal again once the page has the new document, since a reveal before render
    /// finds no anchor.
    public static func revealAfterRender(_ coordinator: BoardCanvasCoordinator, _ address: Address, reason: String) {
        Task { @MainActor [weak coordinator] in
            for delay in [700, 1_600] {
                try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                guard let coordinator else { return }
                coordinator.showRequested(address, reason: reason + " (after render)")
            }
        }
    }

    /// The answer record shared with the voice lands on the held island as the `ask-*` (or `#plan`)
    /// section, and the view moves to it.
    public static func writeAnswer(_ answer: Decide.TurnPlan.SourceAnswer, boardID: UUID,
                                   registry: CanvasCoordinatorRegistry) {
        guard let island = answer.island, let section = answer.section,
              answersWritten.insert(answer.key).inserted else { return }
        Task { @MainActor [weak registry] in
            // Failures release this waiter at once instead of leaving an empty section pending.
            let atMost: Double = 30
            let op = TurnLedger.latest
            TurnLedger.mark(op, "source_answer_section", .queued, fields: ["island": island, "section": section])
            guard let written = await SourceAnswerStore.shared.wait(key: answer.key, atMost: atMost) else {
                Trace.line("source answer section not written island=\(island) section=\(section) reason=no answer text")
                TurnLedger.mark(op, "source_answer_section", .failed, reason: "no_answer_text_within_\(Int(atMost))s")
                return
            }
            guard let coordinator = registry?.coordinator(for: boardID),
                  coordinator.document[island]?.island?.document != nil else {
                Trace.line("source answer section not written island=\(island) section=\(section) reason=no island")
                TurnLedger.mark(op, "source_answer_section", .failed, reason: "no_island")
                return
            }
            TurnLedger.mark(op, "source_answer_section", .done)
            _ = coordinator.updateDocument(islandID: island, journal: true, title: nil) { document in
                document.text = written.inserting(section: section, into: document.text)
            }
            coordinator.showRequested(Address(surface: island, part: section), reason: "source answer \(section)")
            revealAfterRender(coordinator, Address(surface: island, part: section), reason: "source answer \(section)")
            Trace.line("source answer section written island=\(island) section=\(section) checks=\(written.checks.rawValue)"
                       + " labels=\(written.labels.count) steps=\(written.steps.count) same_text=yes")
        }
    }

    /// Writes the hunk on the island straight from the record, and moves the view there. No model
    /// writes it.
    public static func writeUnit(_ show: Decide.TurnPlan.SourceUnitShow, boardID: UUID,
                                 registry: CanvasCoordinatorRegistry) {
        let key = "\(boardID.uuidString)|\(show.island)|\(show.unit)"
        guard let record = SourceRecordStore.shared.record(board: boardID), let unit = record.unit(show.unit),
              let body = unit.body, let coordinator = registry.coordinator(for: boardID),
              coordinator.document[show.island]?.island?.document != nil else {
            Trace.line("source unit not shown id=\(show.island) unit=\(show.unit) reason=no record, hunk or island")
            return
        }
        if unitsShown.insert(key).inserted {
            let id = "code" + unit.id.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
            let part = OpenUILang.statement(id, "Part(\(OpenUILang.string(show.anchor)), \(OpenUILang.list([id + "Block", id + "Evidence"])))")
            let block = OpenUILang.statement(id + "Block",
                                             "CodeBlock(\(OpenUILang.string(unit.lang ?? "text")), \(OpenUILang.string(body)))")
            let evidence = OpenUILang.statement(id + "Evidence", "Evidence([\(OpenUILang.string(unit.label))])")
            _ = coordinator.updateDocument(islandID: show.island, journal: true, title: nil) { document in
                var text = OpenUILang.upsertingRootChild(id, statement: part, in: document.text)
                var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                lines.removeAll { OpenUILang.statementID(of: $0) == id + "Block" || OpenUILang.statementID(of: $0) == id + "Evidence" }
                lines += [block, evidence]
                text = lines.joined(separator: "\n")
                document.text = text
            }
        }
        // The island is presented so the hunk reads at full size, not at the board's overview zoom.
        if coordinator.canvas.presentedIslandID != show.island { _ = coordinator.presentIsland(show.island) }
        coordinator.showRequested(Address(surface: show.island, part: show.anchor), reason: "source unit \(unit.label)")
        revealAfterRender(coordinator, Address(surface: show.island, part: show.anchor),
                          reason: "source unit \(unit.label)")
        Trace.line("source unit shown id=\(show.island) unit=\(unit.id) lines=\(unit.lineStart ?? 0)-\(unit.lineEnd ?? 0)"
                   + " changed=\(unit.changed?.count ?? 0) by=\(show.by) label=\(unit.label) path=\(unit.path ?? "none")")
    }
}
