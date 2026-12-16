import Base
import Foundation

extension WalkStore.CueEvent {
    public static let bargeInWindow: TimeInterval = 1.5

    /// A barge-in while a block is spoken moves the cursor back to the last block heard in full;
    /// any other reset ends the reply. `isSpeaking` is polled every 100 ms.
    public static func reset(_ reason: CueReset, isSpeaking: Bool, lastBargeInAt: Date?,
                              now: Date) -> WalkStore.CueEvent {
        let cutRecently = lastBargeInAt.map { now.timeIntervalSince($0) < bargeInWindow } ?? false
        let playing = isSpeaking || cutRecently
        return reason == .bargeIn ? .cut(speechWasPlaying: playing) : .replyEnded
    }
}
