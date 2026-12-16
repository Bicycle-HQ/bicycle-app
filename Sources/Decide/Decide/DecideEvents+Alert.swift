import Foundation
import Base

extension Decide {
    /// An alert is one line at its urgency, to the local person.
    static func alertPlan(_ text: String, _ urgency: Urgency, channels: ChannelRegistry) -> TurnPlan {
        noticePlan(text, urgency, to: .localPerson, channels: channels)
    }
}
