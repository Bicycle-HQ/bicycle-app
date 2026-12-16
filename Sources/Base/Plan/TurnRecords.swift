import Foundation
import Synchronization

/// The one owner of turn records. Decide writes a turn's record before anything runs; other parts only append outcomes.
public enum TurnRecords {
    /// Turns kept in memory, across boards.
    static let kept = 200
    /// Turns read back per board when it opens.
    public static let restored = 50
    /// Serial, so rows keep their order, and off the turn's path.
    private static let saving = SerialWriter(label: "turn-records.save")
    /// Outcomes that came before their turn's record (words heard, a reply begun); folded in when it is written.
    private static let early = Mutex(Early())
    /// Told the turn id of every turn whose last open ask was answered.
    private static let waitClosed = Mutex<(@Sendable (UUID) -> Void)?>(nil)
    /// Told the board whose asks changed: held, answered or read back.
    private static let asksChanged = Mutex<(@Sendable (UUID) -> Void)?>(nil)

    private struct Early {
        var outcomes: [UUID: [TurnRecord.Outcome]] = [:]
        var order: [UUID] = []
    }

    /// Called once, when the journal opens.
    public static func attach(_ ledger: any TurnRecordLedger) {
        TurnLedger.store.withLock { $0.recordLedger = ledger }
    }

    /// A lower plan version than the one held is ignored; a higher one replaces it and keeps its outcomes and wait.
    public static func record(_ record: TurnRecord) {
        let saved: (TurnRecord, [TurnRecord.Outcome], (any TurnRecordLedger)?)? = TurnLedger.store.withLock { store in
            var record = record
            var held: [TurnRecord.Outcome] = []
            if let previous = store.records[record.op] {
                guard record.planVersion >= previous.planVersion else { return nil }
                record.outcomes = previous.outcomes
                record.run.runIDs = previous.run.runIDs
                record.run.openedTask = previous.run.openedTask
                if previous.run.asksWork == true { record.run.asksWork = true }
                record.waitsOn = previous.waitsOn
                record.delivery = previous.delivery
            } else {
                let op = record.op
                held = early.withLock { $0.outcomes.removeValue(forKey: op) } ?? []
                for outcome in held { fold(outcome, into: &record) }
                store.recordOrder.append(record.op)
                trim(&store)
            }
            record.boardID = record.boardID ?? store.turns[record.op]?.boardID
            store.records[record.op] = record
            return (record, held, store.recordLedger)
        }
        guard case let (record, held, ledger)? = saved else { return }
        Trace.line(record.traceLine)
        save(record, ledger, held: held)
    }

    /// `held` are outcomes that arrived before the record; they are saved after it.
    private static func save(_ record: TurnRecord, _ ledger: (any TurnRecordLedger)?,
                             held: [TurnRecord.Outcome] = []) {
        guard let boardID = record.boardID, let ledger else { return }
        saving.async {
            do {
                try ledger.recordTurn(record)
                for outcome in held { try ledger.recordTurnOutcome(op: record.op, boardID: boardID, outcome: outcome) }
            } catch {
                Trace.line("turn record save failed op=\(TurnLedger.short(record.op))"
                           + " error=\(TurnLedger.token("\(error)"))")
            }
        }
    }

    // MARK: What the turn waits on from the person

    /// Called once, by the app, to withdraw what it showed for a wait once the wait closes.
    public static func onWaitClosed(_ handler: @escaping @Sendable (UUID) -> Void) {
        waitClosed.withLock { $0 = handler }
    }

    /// Called once, by the app, to redraw what shows a board's asks.
    public static func onAsksChanged(_ handler: @escaping @Sendable (UUID) -> Void) {
        asksChanged.withLock { $0 = handler }
    }

    private static func changed(_ boardID: UUID?) {
        guard let boardID, let handler = asksChanged.withLock({ $0 }) else { return }
        handler(boardID)
    }

    /// The one writer of asks: on the turn's own record, else the board's newest turn. A new ask joins the open ones;
    /// one equal to an open ask on the board is that ask. Returns the ask's id.
    @discardableResult
    public static func holdOffer(_ offer: Decide.Offer, op: UUID? = nil, boardID: UUID? = nil,
                                 at: Date = Date()) -> UUID? {
        let held: (UUID, TurnRecord?, (any TurnRecordLedger)?)? = TurnLedger.store.withLock { store in
            let own = op.flatMap { store.records[$0] == nil ? nil : $0 }
            guard let target = own ?? store.recordOrder.last(where: { id in
                boardID == nil || store.records[id]?.boardID == boardID
            }), var record = store.records[target] else { return nil }
            for id in store.recordOrder {
                guard let other = store.records[id], other.boardID == record.boardID,
                      let same = other.waitsOn.asks.first(where: { $0.ask.isOpen && $0.offer == offer }) else { continue }
                return (same.ask.id, nil, nil)
            }
            let ask = OpenAsk(boardID: record.boardID ?? OpenAsk.noBoard, text: offer.asked, actions: offer.actions,
                              place: record.place(of: offer)?.surface, createdAt: at)
            record.waitsOn.asks.append(TurnRecord.WaitsOn.Held(ask: ask, offer: offer))
            store.records[target] = record
            return (ask.id, record, store.recordLedger)
        }
        guard case let (askID, saved, ledger)? = held else {
            Trace.line("turn ask not held kind=\(offer.kind.traceName) reason=no turn record")
            return nil
        }
        guard let saved else { return askID }
        save(saved, ledger)
        Trace.line("turn ask held op=\(TurnLedger.short(saved.op)) ask=\(TurnLedger.short(askID))"
                   + " kind=\(offer.kind.traceName) actions=\(offer.actions.count)")
        changed(saved.boardID)
        return askID
    }

    /// The one writer of answers: an ask ends here and nowhere else. False when it is unknown or already answered.
    @discardableResult
    public static func answer(askID: UUID, actionID: String, source: Decide.TurnSource, at: Date = Date()) -> Bool {
        let done: (TurnRecord, Bool, (any TurnRecordLedger)?)? = TurnLedger.store.withLock { store in
            for id in store.recordOrder.reversed() {
                guard var record = store.records[id],
                      let index = record.waitsOn.asks.firstIndex(where: { $0.ask.id == askID }) else { continue }
                guard record.waitsOn.asks[index].ask.isOpen else { return nil }
                record.waitsOn.asks[index].ask.answer = OpenAsk.Answer(actionID: actionID, source: source, at: at)
                store.records[id] = record
                return (record, !record.waitsOn.isOpen, store.recordLedger)
            }
            return nil
        }
        guard case let (record, turnDone, ledger)? = done else { return false }
        Trace.line("turn ask answered op=\(TurnLedger.short(record.op)) ask=\(TurnLedger.short(askID))"
                   + " action=\(TurnLedger.token(actionID)) source=\(source.rawValue)")
        save(record, ledger)
        if turnDone, let handler = waitClosed.withLock({ $0 }) { handler(record.op) }
        changed(record.boardID)
        return true
    }

    /// A run started for turn `op` answers that turn's open work asks.
    public static func workStarted(op: UUID, source: Decide.TurnSource) {
        let open = record(for: op)?.waitsOn.asks.filter { $0.ask.isOpen && $0.offer.answeredByWork } ?? []
        for held in open { answer(askID: held.ask.id, actionID: AskAction.yesID, source: source) }
    }

    /// The ask and the turn holding it, open or answered.
    public static func ask(id: UUID) -> (turn: UUID, held: TurnRecord.WaitsOn.Held)? {
        TurnLedger.store.withLock { store in
            for op in store.recordOrder {
                if let held = store.records[op]?.waitsOn.asks.first(where: { $0.ask.id == id }) { return (op, held) }
            }
            return nil
        }
    }

    /// The board's asks, open and answered, oldest first.
    public static func asks(board: UUID) -> [OpenAsk] {
        TurnLedger.store.withLock { store in
            store.recordOrder.flatMap { op -> [OpenAsk] in
                guard let record = store.records[op], record.boardID == board else { return [] }
                return record.waitsOn.asks.map(\.ask)
            }
        }.sorted { $0.createdAt < $1.createdAt }
    }

    /// The board's open asks, newest last.
    public static func openAsks(board: UUID) -> [OpenAsk] {
        asks(board: board).filter(\.isOpen)
    }

    /// The turn holding the board's newest open ask; `nil` board means turns with no board. A bare yes answers it.
    public static func waiting(boardID: UUID?) -> TurnRecord? {
        TurnLedger.store.withLock { store in
            store.recordOrder.compactMap { store.records[$0] }
                .filter { $0.boardID == boardID && $0.waitsOn.isOpen }
                .max { ($0.waitsOn.newest?.ask.createdAt ?? .distantPast)
                    < ($1.waitsOn.newest?.ask.createdAt ?? .distantPast) }
        }
    }

    /// Drops the oldest turns past `kept`; a turn with an open ask stays until it is answered.
    private static func trim(_ store: inout TurnLedger.Store) {
        var index = 0
        while store.recordOrder.count > kept, index < store.recordOrder.count {
            let op = store.recordOrder[index]
            if store.records[op]?.waitsOn.isOpen == true {
                index += 1
                continue
            }
            store.recordOrder.remove(at: index)
            store.records[op] = nil
        }
    }

    /// The board's newest turn: the one staging now, when a part runs inside a turn's staging.
    public static func latest(boardID: UUID?) -> TurnRecord? {
        TurnLedger.store.withLock { store in
            for id in store.recordOrder.reversed() {
                if let record = store.records[id], record.boardID == boardID { return record }
            }
            return nil
        }
    }

    // MARK: Which task the words go to

    /// The one writer of `run.openedTask`: the turn's request went out and opened `task`.
    public static func opened(task: UUID, op: UUID) {
        let saved: (TurnRecord, (any TurnRecordLedger)?)? = TurnLedger.store.withLock { store in
            guard var record = store.records[op], record.run.openedTask == nil else { return nil }
            record.run.openedTask = task
            store.records[op] = record
            return (record, store.recordLedger)
        }
        guard case let (record, ledger)? = saved else { return }
        save(record, ledger)
        append(op: op, TurnRecord.Outcome(part: "task", state: "opened"))
    }

    /// The task the board's newest request opened, while words may still continue it.
    public static func justOpenedTask(boardID: UUID?, within window: TimeInterval, now: Date = Date()) -> UUID? {
        TurnLedger.store.withLock { store in
            for id in store.recordOrder.reversed() {
                guard let record = store.records[id], record.boardID == boardID,
                      let task = record.run.openedTask else { continue }
                let opened = record.outcomes.last(where: { $0.part == "task" && $0.state == "opened" })?.at ?? record.at
                return now.timeIntervalSince(opened) <= window ? task : nil
            }
            return nil
        }
    }

    /// The previous turn's request that went unsent: the board's newest turn before `op`, when it asked for work.
    public static func unsentRequest(boardID: UUID?, before op: UUID?) -> String? {
        TurnLedger.store.withLock { store in
            for id in store.recordOrder.reversed() where id != op {
                if let record = store.records[id], record.boardID == boardID { return record.unsentRequest }
            }
            return nil
        }
    }

    // MARK: How the person was told the result

    /// The one writer of `delivery`. A result heard or opened stays so; a lesser way never replaces it.
    public static func delivered(op: UUID, how: TurnRecord.Delivery.How, runID: UUID? = nil, line: String? = nil,
                                 at: Date = Date()) {
        let saved: (TurnRecord, (any TurnRecordLedger)?)? = TurnLedger.store.withLock { store in
            guard var record = store.records[op] else { return nil }
            if let done = record.delivery, done.isDone, how != .opened { return nil }
            record.delivery = TurnRecord.Delivery(how: how, at: at, runID: runID ?? record.delivery?.runID,
                                                  line: line ?? record.delivery?.line)
            store.records[op] = record
            return (record, store.recordLedger)
        }
        guard case let (record, ledger)? = saved else { return }
        Trace.line("turn delivered op=\(TurnLedger.short(op)) how=\(how.rawValue)")
        save(record, ledger)
    }

    /// Results not yet heard or opened, oldest first; `boardID` nil means every board.
    public static func untold(boardID: UUID? = nil) -> [TurnRecord] {
        TurnLedger.store.withLock { store in
            store.recordOrder.compactMap { id in
                guard let record = store.records[id], let delivery = record.delivery, !delivery.isDone,
                      boardID == nil || record.boardID == boardID else { return nil }
                return record
            }
        }
    }

    public static func record(for op: UUID) -> TurnRecord? {
        TurnLedger.store.withLock { $0.records[op] }
    }

    /// The turn a run or island job was bound to (`TurnLedger.bindRun`); nil for work no turn started.
    public static func record(boundTo runID: UUID) -> TurnRecord? {
        TurnLedger.store.withLock { store -> TurnRecord? in
            for op in store.recordOrder.reversed() {
                if let record = store.records[op], record.run.runIDs.contains(runID) { return record }
            }
            return nil
        }
    }

    /// The newest run of the newest turn whose run fills the quick island `islandID`.
    public static func runFilling(quickIsland islandID: String) -> UUID? {
        TurnLedger.store.withLock { store -> UUID? in
            for op in store.recordOrder.reversed() {
                guard let record = store.records[op], record.runFillsQuickIsland,
                      case let .new(reserved) = record.island.placement, reserved.contains(islandID) else { continue }
                return record.run.runIDs.last
            }
            return nil
        }
    }

    /// What the channels captured on turn `op`.
    public static func attachments(for op: UUID) -> [TurnAttachment] {
        record(for: op)?.attachments ?? []
    }

    /// What a turn captures now, less what an earlier turn's record already holds: each capture belongs to one turn.
    public static func unclaimed(_ captured: [TurnAttachment]) -> [TurnAttachment] {
        let held: Set<String> = TurnLedger.store.withLock { store in
            Set(store.records.values.flatMap { $0.attachments ?? [] }.compactMap(\.captureKey))
        }
        return captured.filter { $0.captureKey.map { !held.contains($0) } ?? true }
    }

    /// The record's outcomes, or those held for a turn with no record yet.
    public static func outcomes(for op: UUID) -> [TurnRecord.Outcome] {
        TurnLedger.store.withLock { store in
            store.records[op]?.outcomes ?? early.withLock { $0.outcomes[op] ?? [] }
        }
    }

    /// A turn with no record yet holds the outcome until its record is written.
    public static func append(op: UUID, _ outcome: TurnRecord.Outcome) {
        let saved: (UUID, (any TurnRecordLedger)?)? = TurnLedger.store.withLock { store in
            guard var record = store.records[op] else {
                early.withLock { held in
                    if held.outcomes[op] == nil {
                        held.order.append(op)
                        while held.order.count > kept { held.outcomes[held.order.removeFirst()] = nil }
                    }
                    held.outcomes[op, default: []].append(outcome)
                }
                return nil
            }
            fold(outcome, into: &record)
            store.records[op] = record
            return record.boardID.map { ($0, store.recordLedger) }
        }
        guard case let (boardID, ledger?)? = saved else { return }
        saving.async {
            do { try ledger.recordTurnOutcome(op: op, boardID: boardID, outcome: outcome) } catch {
                Trace.line("turn outcome save failed op=\(TurnLedger.short(op)) error=\(TurnLedger.token("\(error)"))")
            }
        }
    }

    /// The one rule for adding an outcome, live or read back.
    public static func fold(_ outcome: TurnRecord.Outcome, into record: inout TurnRecord) {
        record.outcomes.append(outcome)
        if let runID = outcome.runID, !record.run.runIDs.contains(runID) { record.run.runIDs.append(runID) }
    }

    /// Once per board per launch. Live records are never overwritten.
    public static func restore(boardID: UUID) {
        let ledger: (any TurnRecordLedger)? = TurnLedger.store.withLock { store in
            guard let ledger = store.recordLedger, store.restoredBoards.insert(boardID).inserted else { return nil }
            return ledger
        }
        guard let ledger else { return }
        let records: [TurnRecord]
        // Waits for saves still queued, so a turn said just before is read back too.
        do { records = try saving.sync { try ledger.turnRecords(boardID: boardID, last: restored) } } catch {
            Trace.line("turn records restore failed board=\(TurnLedger.short(boardID))"
                       + " error=\(TurnLedger.token("\(error)"))")
            return
        }
        let added: Int = TurnLedger.store.withLock { store in
            let fresh = records.filter { store.records[$0.op] == nil }
            for record in fresh { store.records[record.op] = record }
            // Read-back turns are older than live ones, so they are evicted first.
            store.recordOrder.insert(contentsOf: fresh.map(\.op), at: 0)
            trim(&store)
            return fresh.count
        }
        Trace.line("turn records restored board=\(TurnLedger.short(boardID)) count=\(added)"
                   + " waiting=\(records.filter(\.waitsOn.isOpen).count)")
        if added > 0 { changed(boardID) }
    }
}
