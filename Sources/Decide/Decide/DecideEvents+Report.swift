import Foundation
import Base

extension Decide {
    /// A report lands as its notice alone, at its urgency, to whoever asked; claims and changes are not spoken.
    static func reportPlan(_ report: Report, _ urgency: Urgency, channels: ChannelRegistry) -> TurnPlan {
        noticePlan(report.notice, urgency, to: report.requestedBy, channels: channels)
    }
}
