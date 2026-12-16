import Base
import Foundation
import Synchronization

/// The host plays one utterance as one piece, so `speechStarted` covers every part.
public final class HostSpeaker: Speaker, Sendable {
    public typealias Send = @Sendable (CoreCommand) -> Void

    private struct Waiting {
        var continuation: CheckedContinuation<Heard, Never>
        var onStarted: (@Sendable () -> Void)?
    }

    private let send: Send
    private let state = Mutex<(nextID: Int, waiting: [String: Waiting], cancelledEarly: Set<String>)>((1, [:], []))

    public init(send: @escaping Send) {
        self.send = send
    }

    public static func kindName(_ kind: SpeechKind) -> String {
        switch kind {
        case .reply: "reply"
        case .aside: "aside"
        case .announcement: "announcement"
        case .taskEvent: "taskEvent"
        }
    }

    public func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard {
        await say(utterance, as: kind, onPartStarted: nil, proceed: nil)
    }

    public func say(_ utterance: Utterance, as kind: SpeechKind, onPartStarted: (@Sendable (Int) -> Void)?,
                    proceed: (@Sendable () async -> Bool)?) async -> Heard {
        let notPlayed = Heard(parts: utterance.parts.map { ($0.text, nil) })
        if let proceed, !(await proceed()) { return notPlayed }
        guard !utterance.parts.isEmpty else { return notPlayed }
        let id = state.withLock { s -> String in
            defer { s.nextID += 1 }
            return "speech-\(s.nextID)"
        }
        let partCount = utterance.parts.count
        var onStarted: (@Sendable () -> Void)?
        if let onPartStarted {
            onStarted = { for index in 0..<partCount { onPartStarted(index) } }
        }
        defer { state.withLock { _ = $0.cancelledEarly.remove(id) } }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Heard, Never>) in
                let registered = state.withLock { s -> Bool in
                    if s.cancelledEarly.remove(id) != nil { return false }
                    s.waiting[id] = Waiting(continuation: continuation, onStarted: onStarted)
                    return true
                }
                guard registered else { return continuation.resume(returning: notPlayed) }
                send(.speak(id: id, text: utterance.text, kind: Self.kindName(kind), owner: utterance.owner ?? ""))
            }
        } onCancel: {
            let waiting = state.withLock { s -> Waiting? in
                if let waiting = s.waiting.removeValue(forKey: id) { return waiting }
                s.cancelledEarly.insert(id)
                return nil
            }
            guard let waiting else { return }
            if let owner = utterance.owner { send(.cancelSpeech(owner: owner)) }
            waiting.continuation.resume(returning: notPlayed)
        }
    }

    public func cancelSpeech(owner: String) async {
        // The host answers each speech it cuts with `speechEnded`.
        send(.cancelSpeech(owner: owner))
    }

    static func isOwn(_ id: String) -> Bool { id.hasPrefix("speech-") }

    /// An ID it stopped waiting on is dropped here, never passed on.
    @discardableResult
    public func receive(_ event: CoreEvent) -> Bool {
        switch event {
        case let .speechStarted(id):
            let (known, onStarted) = state.withLock { s -> (Bool, (@Sendable () -> Void)?) in
                guard let waiting = s.waiting[id] else { return (false, nil) }
                s.waiting[id]?.onStarted = nil
                return (true, waiting.onStarted)
            }
            guard known else { return Self.isOwn(id) }
            onStarted?()
            return true
        case let .speechEnded(id, heard):
            guard let waiting = state.withLock({ $0.waiting.removeValue(forKey: id) }) else { return Self.isOwn(id) }
            waiting.continuation.resume(returning: heard)
            return true
        default:
            return false
        }
    }
}
