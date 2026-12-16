import Foundation
import Base

/// Which engine speaks an utterance. PocketTTS drops below real time with a second CoreML model on
/// the ANE, so the system voice stays as fallback.
public enum SpeechRoutePolicy {

    public enum Route: String, Sendable, Equatable {
        case pocketTTS
        case systemVoice
    }

    /// About half the player's 480 ms runway: an announcement lands in a closing gap. Never silence, never dropped.
    public static let announcementReadinessBudget: TimeInterval = 0.25

    /// A background agent's CoreML residency lasts its run, so a recent starvation means the ANE is still busy.
    public static let contentionWindow: TimeInterval = 60

    public static func route(kind: PlaybackKind, choice: TTSEngineChoice,
                             pocketReady: Bool, contended: Bool) -> Route {
        guard choice == .pocket else { return .systemVoice }
        // Covers still downloading and failed to load alike.
        guard pocketReady else { return .systemVoice }
        if kind == .announcement, contended { return .systemVoice }
        return .pocketTTS
    }

    /// Warm at launch and when Settings closes: a cold load exceeds `announcementReadinessBudget`. Only if chosen (939 MB).
    public static func shouldWarm(choice: TTSEngineChoice) -> Bool {
        choice == .pocket
    }
}

/// Not an actor: read once per reply on the hottest voice path, for a single `Date` comparison.
public final class SpeechContentionMonitor: @unchecked Sendable {
    private let window: TimeInterval
    private let lock = NSLock()
    /// The window runs from the latest underrun, not the first.
    private var lastUnderrun: Date?

    public init(window: TimeInterval = SpeechRoutePolicy.contentionWindow) {
        self.window = window
    }

    public func recordUnderrun(at moment: Date = Date()) {
        lock.lock()
        if let existing = lastUnderrun, existing > moment { lock.unlock(); return }
        lastUnderrun = moment
        lock.unlock()
    }

    public func isContended(at moment: Date = Date()) -> Bool {
        lock.lock()
        let last = lastUnderrun
        lock.unlock()
        guard let last else { return false }
        return moment.timeIntervalSince(last) <= window
    }
}
