import Foundation
import Base

/// `play` returns when the host answers `speechEnded`; `cancelCurrent` emits `cancelSpeech` and returns at once.
public actor CommandUtterancePlayer: UtterancePlaying {
    public let owner: String
    private let emit: @Sendable (CoreCommand) -> Void
    private var next = 0
    private var waiting: [String: (onStart: (@Sendable () -> Void)?, done: CheckedContinuation<Void, Never>)] = [:]
    /// Answers that arrived before their `play` was waiting.
    private var early: [String: Bool] = [:]
    private var earlyUnplayed: Set<String> = []
    /// Their late `speechEnded` only brings what was heard.
    private var cancelled: Set<String> = []
    /// Read for a barge-in's cut. Kept for the last 32.
    public private(set) var heardLog: [(id: String, heard: Heard)] = []

    public init(owner: String = "reply", emit: @escaping @Sendable (CoreCommand) -> Void) {
        self.owner = owner
        self.emit = emit
    }

    public func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        await play(chunk, kind: .reply, onStart: onStart)
    }

    public func play(_ chunk: SpeechChunk, kind: PlaybackKind, onStart: @escaping @Sendable () -> Void) async {
        next += 1
        let id = "\(owner)-\(next)"
        emit(.speak(id: id, text: chunk.text, kind: kind.rawValue, owner: owner))
        if let ended = early.removeValue(forKey: id) {
            if earlyUnplayed.remove(id) == nil { onStart() }
            if ended { return }
        }
        await withCheckedContinuation { continuation in
            waiting[id] = (onStart, continuation)
        }
    }

    public func cancelCurrent() async {
        guard !waiting.isEmpty else { return }
        emit(.cancelSpeech(owner: owner))
        let all = waiting
        waiting = [:]
        cancelled.formUnion(all.keys)
        for (_, entry) in all { entry.done.resume() }
    }

    public func heard(for id: String) -> Heard? {
        heardLog.last { $0.id == id }?.heard
    }

    public var rememberedCount: Int { early.count + earlyUnplayed.count + cancelled.count }

    static let memory = 64

    /// A stray answer (another player's id) is dropped.
    private func isOwn(_ id: String) -> Bool {
        let prefix = owner + "-"
        guard id.hasPrefix(prefix), let number = Int(id.dropFirst(prefix.count)) else { return false }
        return number >= 1 && number <= next
    }

    private func prune() {
        let prefix = owner + "-"
        let floor = next - Self.memory
        guard floor > 0 else { return }
        func recent(_ id: String) -> Bool { (Int(id.dropFirst(prefix.count)) ?? 0) > floor }
        early = early.filter { recent($0.key) }
        earlyUnplayed = earlyUnplayed.filter(recent)
        cancelled = cancelled.filter(recent)
    }

    public func started(_ id: String) {
        guard isOwn(id) else { return }
        if cancelled.contains(id) { return }
        guard var entry = waiting[id] else {
            if early[id] == nil { early[id] = false }
            return
        }
        entry.onStart?()
        entry.onStart = nil
        waiting[id] = entry
    }

    public func ended(_ id: String, heard: Heard? = nil) {
        guard isOwn(id) else {
            Trace.line("speech: speechEnded for \(id), which \(owner) never sent; dropped")
            return
        }
        defer { prune() }
        if let heard {
            heardLog.append((id, heard))
            if heardLog.count > 32 { heardLog.removeFirst(heardLog.count - 32) }
        }
        if cancelled.remove(id) != nil { return }
        // A line with only `notPlayed` chunks never started, so nothing reads it as Canvas speaking.
        let neverPlayed = heard.map { !$0.chunks.isEmpty && $0.chunks.allSatisfy { $0.playback == .notPlayed } } ?? false
        guard let entry = waiting.removeValue(forKey: id) else {
            if neverPlayed, early[id] == nil { earlyUnplayed.insert(id) }
            early[id] = true
            return
        }
        if !neverPlayed { entry.onStart?() }
        entry.done.resume()
    }
}

/// The board the engine's speech is for: the voice session's, else the board last worked on. Read by the players' emit off the main actor.
final class SpeechBoard: @unchecked Sendable {
    private let lock = NSLock()
    private var board: UUID?

    var value: UUID? { lock.lock(); defer { lock.unlock() }; return board }
    func set(_ id: UUID?) { lock.lock(); board = id; lock.unlock() }
}

extension CoreCommand {
    /// Speech commands take `board`; others are unchanged.
    func onBoard(_ board: UUID?) -> CoreCommand {
        switch self {
        case let .speak(id, text, kind, owner, nil): .speak(id: id, text: text, kind: kind, owner: owner, boardID: board)
        case let .cancelSpeech(owner, nil): .cancelSpeech(owner: owner, boardID: board)
        default: self
        }
    }
}
