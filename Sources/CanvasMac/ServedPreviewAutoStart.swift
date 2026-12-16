import Base
import Runtime
import Stage
import Foundation

/// A served preview starts once looked at for `dwell` seconds, at most once per session.
/// A crashed or stopped unit keeps its holder and is never started here; px0 islands reconnect on their own.
@MainActor
final class ServedPreviewAutoStart {
    static let dwell: TimeInterval = 0.5
    static let tick: Duration = .milliseconds(250)

    private weak var model: AppModel?
    private var tried: Set<ServeHolder> = []
    private var inViewSince: [ServeHolder: Date] = [:]
    private var watches: [UUID: (coordinator: ObjectIdentifier, task: Task<Void, Never>)] = [:]

    init(model: AppModel) { self.model = model }

    /// A Start by hand or voice counts: the island is not started again on its own.
    func noteStarted(islandID: String, boardID: UUID) {
        tried.insert(ServeHolder(boardID: boardID, token: islandID))
    }

    /// Idempotent per coordinator; a new one (as after Clear Board) replaces the old watch.
    func watch(_ coordinator: BoardCanvasCoordinator) {
        let boardID = coordinator.boardID
        let id = ObjectIdentifier(coordinator)
        if watches[boardID]?.coordinator == id { return }
        watches[boardID]?.task.cancel()
        let task = Task { [weak self, weak coordinator] in
            while !Task.isCancelled {
                guard let coordinator else { return }
                self?.check(coordinator)
                try? await Task.sleep(for: Self.tick)
            }
        }
        watches[boardID] = (id, task)
    }

    private func check(_ coordinator: BoardCanvasCoordinator) {
        guard let model else { return }
        let boardID = coordinator.boardID
        let canvas = coordinator.canvas
        let now = Date()
        for island in canvas.islands where island.kind == .island {
            let holder = ServeHolder(boardID: boardID, token: island.id)
            guard !tried.contains(holder),
                  let descriptor = coordinator.previewDescriptor(for: island.id),
                  !Px0Server.isPx0Island(island.id, descriptor: descriptor),
                  model.servedState(boardID: boardID, islandID: island.id, descriptor: descriptor)?.state == .notStarted,
                  canvas.isMostlyInView(island.id) else {
                inViewSince[holder] = nil
                continue
            }
            let since = inViewSince[holder] ?? now
            inViewSince[holder] = since
            guard now.timeIntervalSince(since) >= Self.dwell else { continue }
            inViewSince[holder] = nil
            tried.insert(holder)
            let presented = canvas.presentedIslandID == island.id
            Trace.line("served preview auto-start island=\(island.id) board=\(String(boardID.uuidString.prefix(8))) "
                       + "kind=\(descriptor.recipe?.kind.rawValue ?? "?") presented=\(presented)")
            model.startServedIsland(islandID: island.id, boardID: boardID,
                                    label: "Preview — \(descriptor.title.prefix(48))")
        }
    }
}
