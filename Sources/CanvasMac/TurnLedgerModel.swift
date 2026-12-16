import Base
import Foundation
import Observation
import Synchronization
import SwiftUI

/// Show every part of the current turn and the step a model is on. Refreshed at most ten times a second.
@MainActor
@Observable
final class TurnLedgerModel {
    static let shared = TurnLedgerModel()

    private(set) var turns: [TurnLedger.Turn] = []
    private(set) var pill: String?
    private(set) var generations: [UUID: TurnLedger.Generation] = [:]

    func generation(on boardID: UUID) -> TurnLedger.Generation? { generations[boardID] }

    private var started = false
    private nonisolated static let pending = Mutex(false)
    private let generationWatch = TurnLedger.GenerationWatch()

    func start() {
        guard !started else { return }
        started = true
        TurnLedger.observe {
            let first = TurnLedgerModel.pending.withLock { pending -> Bool in
                defer { pending = true }
                return !pending
            }
            guard first else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                TurnLedgerModel.pending.withLock { $0 = false }
                TurnLedgerModel.shared.refresh()
            }
        }
        refresh()
    }

    private func refresh() {
        turns = TurnLedger.current()
        pill = TurnLedger.pillLine()
        generations = generationWatch.refresh().current
    }
}

struct TurnLedgerRows: View {
    let model = TurnLedgerModel.shared

    var body: some View {
        if !model.turns.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Turn parts")
                    .font(.caption.weight(.semibold))
                ForEach(model.turns) { turn in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("op \(String(turn.op.uuidString.lowercased().prefix(8)))"
                             + (turn.ended ? " · ended" : "")
                             + (turn.open.isEmpty ? "" : " · open: \(turn.open.map(\.name).joined(separator: ", "))"))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                        ForEach(turn.parts) { part in
                            Text(Self.row(part, began: turn.began))
                                .font(.caption2.monospaced())
                                .foregroundStyle(Self.color(part.state))
                                .lineLimit(2)
                        }
                    }
                }
            }
            .textSelection(.enabled)
        }
    }

    /// Times only: no model or provider name is shown.
    static func row(_ part: TurnLedger.Part, began: Date) -> String {
        func rel(_ date: Date?) -> String {
            date.map { String(max(0, Int($0.timeIntervalSince(began) * 1000))) } ?? "-"
        }
        var text = "\(part.name)  \(part.state.rawValue)  \(rel(part.started))/\(rel(part.firstOutput))/\(rel(part.ended)) ms"
        let keys: [(String, String)] = [("queued_ms", "queued"), ("ttft_ms", "ttft"), ("total_ms", "total"),
                                        ("prompt_chars", "in"), ("output_chars", "out"), ("context_chars", "ctx")]
        let extra = keys.compactMap { key, label in
            part.fields[key].flatMap { $0 == "-" ? nil : "\(label) \($0)" }
        }
        if !extra.isEmpty { text += "  " + extra.joined(separator: " · ") }
        if part.background { text += "  bg" }
        if let reason = part.reason { text += "  \(reason)" }
        return text
    }

    static func color(_ state: TurnLedger.State) -> Color {
        switch state {
        case .failed, .timedOut: .red
        case .cancelled: .orange
        case .done: .secondary
        case .queued, .started, .firstOutput: .primary
        }
    }
}
