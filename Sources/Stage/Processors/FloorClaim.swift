import Foundation
import Base

/// Claims the floor when the turn ends, right after `UserContextAggregator`, so a pending notice
/// cannot slip in ahead of the reply. `SpeakerSink` releases it.
public actor FloorClaim: FrameProcessor {
    private let speaker: QueueSpeaker

    public init(speaker: QueueSpeaker) { self.speaker = speaker }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        if let request = frame as? LLMRequestFrame {
            speaker.claimFloor(turn: request.operationID)
        } else if frame is UserStartedSpeakingFrame {
            // A notice waiting for a pause does not start while the person is speaking.
            speaker.personStartedSpeaking()
        } else if frame is UserStoppedSpeakingFrame {
            speaker.personStoppedSpeaking()
        } else if let partial = frame as? InterimTranscriptionFrame,
                  !partial.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            speaker.personSaidWords()
        }
        return .pass
    }
}
