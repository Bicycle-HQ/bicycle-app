import Base
import Foundation

extension ConversationPresentation {
    /// Readiness is checked only while no conversation runs, so a stale `.preparing` never disables the stop button.
    public func control(readiness: Readiness) -> Control {
        switch status {
        case .live:
            return Control(
                title: "Stop", systemImage: "stop.fill", isEnabled: true,
                detail: statusLabel, isActive: true)

        case .starting:
            return Control(
                title: "Starting…", systemImage: "hourglass", isEnabled: false,
                detail: startingDetail ?? "Preparing voice…",
                isActive: true)

        case .stopping:
            return Control(
                title: "Stopping…", systemImage: "hourglass", isEnabled: false,
                detail: nil, isActive: false)

        case .idle, .failed:
            switch readiness {
            case let .preparing(message):
                return Control(
                    title: "Preparing…", systemImage: "hourglass", isEnabled: false,
                    detail: message, isActive: false)
            case let .unavailable(reason):
                return Control(
                    title: "Talk", systemImage: "exclamationmark.triangle", isEnabled: false,
                    detail: reason, isActive: false)
            case .ready:
                // `.failed` stays enabled: trying again is the only recovery, and `beginStarting()` clears the error.
                return Control(
                    title: "Talk", systemImage: "mic.fill", isEnabled: true,
                    detail: nil, isActive: false)
            }
        }
    }

    public var statusLabel: String {
        switch status {
        case .idle: return "Off"
        case .starting: return "Starting…"
        case .stopping: return "Stopping…"
        case .failed: return "Stopped"
        case .live:
            switch state {
            case .off: return "Idle"
            case .listening: return isMicMuted ? "Muted" : "Listening"
            case .hearing: return "Hearing you"
            case .thinking: return "Thinking"
            case .speaking: return "Speaking"
            case .confirming: return "Waiting for you"
            }
        }
    }
}
