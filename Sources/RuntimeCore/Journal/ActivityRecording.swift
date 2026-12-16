import Base
import Foundation

public protocol ActivityRecording: AnyObject, Sendable {
    /// Fire and forget; an empty batch does nothing.
    func record(_ appends: [ActivityAppend])
    func runs(boardID: UUID) -> [ActivityRun]
    func events(runID: UUID) -> [ActivityRecord]
}
