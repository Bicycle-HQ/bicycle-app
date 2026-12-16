import Foundation
import Base
import Compose
import Decide
import Stage
import Work

package struct AppBoardSnapshotSources: BoardSnapshotSources {
    /// `nil` keeps none.
    package let reportStore: ReportStore?

    package init(reports: ReportStore? = nil) {
        self.reportStore = reports
    }

    package func reports(board: UUID) -> [Decide.Report] {
        reportStore?.reports(board: board) ?? []
    }

    package func reportEntries(_ reports: [Decide.Report],
                              resolve: (Address) -> (address: Address, shown: Address?, name: String))
        -> [Decide.ReportEntry] {
        Decide.ReportEntry.entries(reports, claimAddress: { ReportBuilder.address(for: $0) }, resolve: resolve)
    }

    package func followUpQuestions(in document: String) -> [String] {
        AuthoringFollowUps.questions(in: document)
    }
}

extension AppBoardStateProvider {
    public init(boardID: UUID, registry: CanvasCoordinatorRegistry, walks: WalkStore,
                openTasks: (@Sendable @MainActor (UUID) -> [Decide.BoardState.OpenTask])? = nil,
                cache: BoardPlaceCache = BoardPlaceCache(), reports: ReportStore? = nil) {
        self.init(boardID: boardID, registry: registry, walks: walks,
                  sources: AppBoardSnapshotSources(reports: reports), openTasks: openTasks, cache: cache)
    }

    package static func snapshot(objects: [CanvasObject], islandInView: String?, subjectIsland: String?,
                                 openTasks: [Decide.BoardState.OpenTask], walks: WalkStacks,
                                 sketchID: String? = nil, cache: BoardPlaceCache = BoardPlaceCache(),
                                 reports: [Decide.Report] = []) -> Decide.BoardState {
        snapshot(objects: objects, islandInView: islandInView, subjectIsland: subjectIsland, openTasks: openTasks,
                 walks: walks, sketchID: sketchID, cache: cache, reports: reports,
                 sources: AppBoardSnapshotSources())
    }
}
