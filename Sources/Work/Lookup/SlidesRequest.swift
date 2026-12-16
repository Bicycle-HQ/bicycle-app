import Foundation
import Base
import Runtime

/// A run asked from a deck island, or with one in view, works in the deck's workspace.
public struct SlidesRoute: Sendable, Equatable {
    public let folder: String
    public let canvasOwned: Bool

    public init(folder: String, canvasOwned: Bool) {
        self.folder = folder
        self.canvasOwned = canvasOwned
    }
}

/// Facts about the board only, never the words.
public struct SlidesRouteRequest: Sendable {
    public let boardID: UUID?
    public let originIslandID: String?
    public let subjectIslandID: String?
}

public enum SlidesRequest {

    public static let guideFile = "BICYCLE.md"

    /// Packages install when a deck is first served, not here; nil when the template could not be
    /// copied.
    public static func workspace() -> String? {
        let workspace = SlidesWorkspace.shared
        let guide = workspace.folder.appendingPathComponent(guideFile)
        if !FileManager.default.fileExists(atPath: guide.path) {
            do {
                try workspace.syncTemplate()
            } catch {
                Trace.line("slides workspace not copied: \(error.localizedDescription)")
                return nil
            }
        }
        return workspace.folder.path
    }

    /// Any run can make a deck, but an unrelated brief carries no deck instructions.
    public static func standingLine(workspace: String) -> String {
        "Bicycle can show slide decks. To make or change one (unless the brief names another deck folder), "
            + "work in \(workspace), read \(guideFile) there first, and return a recipe of kind open_slide "
            + "with cwd \"\(workspace)\"."
    }
}
