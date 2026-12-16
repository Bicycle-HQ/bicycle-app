import Base
import Foundation

// Whiteboard edits get one response per batch, held while the person talks or a reply plays, and
// none for cosmetic edits. A batch ends the person's chosen wait after the last edit or speech.

/// Holds one `EditResponseGate` per board and polls them while any has a
/// drawing period running.
@MainActor
public final class BoardEditResponder {
    static let pollInterval: Duration = .milliseconds(200)

    private var gates: [UUID: EditResponseGate] = [:]
    private var held: Set<UUID> = []
    private var poller: Task<Void, Never>?
    private let talking: @MainActor () -> Bool
    private let respond: @MainActor (UUID, EditResponseGate.Response) -> Void
    /// Seconds, read when a period starts.
    private let wait: @MainActor () -> TimeInterval
    /// Told when a board's drawing period starts (`true`) and ends.
    private let drawing: @MainActor (UUID, Bool) -> Void

    public init(talking: @escaping @MainActor () -> Bool,
                 wait: @escaping @MainActor () -> TimeInterval = { EditResponseGate.defaultWait },
                 drawing: @escaping @MainActor (UUID, Bool) -> Void = { _, _ in },
                 respond: @escaping @MainActor (UUID, EditResponseGate.Response) -> Void) {
        self.talking = talking
        self.wait = wait
        self.drawing = drawing
        self.respond = respond
    }

    public func isDrawing(board: UUID) -> Bool {
        gates[board]?.isDrawing ?? false
    }

    public func record(_ edits: [Decide.BoardEdit], board: UUID) {
        guard !edits.isEmpty else { return }
        let now = Date()
        let starts = gates[board] == nil
        var gate = gates[board] ?? EditResponseGate(wait: min(max(wait(), EditResponseGate.waitRange.lowerBound),
                                                              EditResponseGate.waitRange.upperBound))
        gate.talking(talking(), at: now)
        gate.record(edits, at: now)
        gates[board] = gate
        if starts {
            Trace.line("drawing period started, reply after ~\(Int(gate.wait)) s with no edit or speech "
                       + "board=\(board.uuidString.prefix(8))")
            drawing(board, true)
        }
        startPolling()
    }

    /// Words kept as context during the drawing period, with no reply.
    public func heard(_ words: String, board: UUID) {
        guard var gate = gates[board] else { return }
        gate.heard(words, at: Date())
        gates[board] = gate
        Trace.line("drawing period: speech kept as context, period extended board=\(board.uuidString.prefix(8))")
    }

    /// The answer covers the edits waiting.
    public func answered(board: UUID) {
        guard var gate = gates[board] else { return }
        gate.answered(at: Date())
        gates[board] = gate
        Trace.line("drawing period: direct answer covers the edits so far board=\(board.uuidString.prefix(8))")
    }

    private func startPolling() {
        guard poller == nil else { return }
        poller = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await sleepWithoutStalling(for: Self.pollInterval)
                if !self.poll() { break }
            }
            self?.poller = nil
        }
    }

    /// Returns whether any gate still waits.
    private func poll() -> Bool {
        let now = Date()
        let isTalking = talking()
        for (board, var gate) in gates {
            gate.talking(isTalking, at: now)
            let outcome = gate.poll(at: now)
            gates[board] = gate.isEmpty ? nil : gate
            if gate.isEmpty { drawing(board, false) }
            switch outcome {
            case .held:
                if held.insert(board).inserted {
                    Trace.line("edit response held, person speaking or reply playing "
                                         + "board=\(board.uuidString.prefix(8))")
                }
            case .waiting, .nothing:
                break
            case let .dropped(edits):
                held.remove(board)
                Trace.line("drawing period ended: nothing that changes meaning, no response (\(edits.count) edit(s)) "
                                     + "board=\(board.uuidString.prefix(8))")
            case let .respond(response):
                if held.remove(board) != nil {
                    Trace.line("edit response released after turn board=\(board.uuidString.prefix(8))")
                }
                Trace.line("drawing period ended: \(response.edits.count) change(s), \(response.heard.count) "
                           + "spoken line(s) board=\(board.uuidString.prefix(8))")
                Trace.line("event change by person, address \(response.primary.address.surface)#\(response.primary.address.part ?? "") "
                                     + "kind=\(response.primary.kind.traceName) words=\(response.words)")
                respond(board, response)
            }
        }
        return !gates.isEmpty
    }
}
