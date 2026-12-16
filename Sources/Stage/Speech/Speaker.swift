import Foundation
import Base

/// `heard()` returns once every part has an outcome: the player's report, or the queue's word
/// (dropped, played out, cut).
public final class Speaking: @unchecked Sendable {
    let owner: String?
    private let texts: [String]
    private let lock = NSLock()
    /// `nil` inside means not played.
    private var outcomes: [Int: UtterancePlayback?] = [:]
    private var started: Set<Int> = []
    private var result: Heard?
    private var waiters: [CheckedContinuation<Heard, Never>] = []
    var onSettled: (@Sendable () -> Void)?

    init(texts: [String], owner: String?) {
        self.texts = texts
        self.owner = owner
    }

    public var isSettled: Bool { lock.lock(); defer { lock.unlock() }; return result != nil }

    public func heard() async -> Heard {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func report(_ index: Int, _ playback: UtterancePlayback) { resolve(index) { _ in playback } }

    @discardableResult
    func partStarted(_ index: Int) -> Bool {
        lock.lock()
        let first = started.isEmpty
        started.insert(index)
        lock.unlock()
        return first
    }

    /// Counts only when the player has not reported on the part.
    func ended(_ index: Int, _ end: SpeechQueue.ChunkEnd) {
        switch end {
        case .dropped: resolve(index) { _ in nil }
        case .sessionPlayedOut: resolve(index) { self.synthesized($0, .complete) }
        case .sessionCut: resolve(index) { self.cutOutcomeLocked($0) }
        }
    }

    func playbackFinished() { settle { self.synthesized($0, .complete) } }

    /// A started part counts as cut, an unstarted one as not played.
    func cut() { settle { self.cutOutcomeLocked($0) } }

    private func synthesized(_ index: Int, _ outcome: UtterancePlayback.Outcome) -> UtterancePlayback {
        UtterancePlayback(tag: UtteranceTag(id: 0, owner: owner, text: texts[index]), outcome: outcome)
    }

    /// Must be called with `lock` held.
    private func cutOutcomeLocked(_ index: Int) -> UtterancePlayback? {
        started.contains(index) ? synthesized(index, .cut) : nil
    }

    /// First outcome wins. `outcome` runs under the lock.
    private func resolve(_ index: Int, _ outcome: (Int) -> UtterancePlayback?) {
        lock.lock()
        guard result == nil, outcomes[index] == nil else { lock.unlock(); return }
        outcomes[index] = .some(outcome(index))
        let done = outcomes.count == texts.count
        lock.unlock()
        if done { settle { _ in nil } }
    }

    /// `unresolved` runs under the lock.
    private func settle(unresolved: (Int) -> UtterancePlayback?) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        let parts: [(text: String, playback: UtterancePlayback?)] = texts.indices.map { index in
            if let outcome = outcomes[index] { return (texts[index], outcome) }
            return (texts[index], unresolved(index))
        }
        let heard = Heard(parts: parts)
        result = heard
        let waiting = waiters
        waiters.removeAll()
        let settled = onSettled
        lock.unlock()
        for waiter in waiting { waiter.resume(returning: heard) }
        settled?()
    }
}

/// `sequence` rises with every event and id.
public enum SpokenLineEvent: Sendable, Equatable {
    case started(line: UInt64, text: String, owner: String?, sequence: UInt64)
    case ended(line: UInt64, sequence: UInt64)
}

/// The only caller of `SpeechQueue.enqueue`. A class taking the caller's isolation, not an actor,
/// so the first audio is one hop away.
public final class QueueSpeaker: Speaker, @unchecked Sendable {
    public let queue: SpeechQueue
    private let lock = NSLock()
    private var open: [ObjectIdentifier: Speaking] = [:]
    /// The reply arrives a word at a time; the `said` log wants one line per sentence.
    private var saidPending: SaidPending?

    private struct SaidPending {
        let owner: String?
        let kind: SpeechKind
        var texts: [String]
    }

    /// A reply has the floor from the end of the person's turn until its `TTSStoppedFrame`. A
    /// `waitForPause` notice waits for `.free`.
    public enum Floor: Sendable, Equatable {
        case free
        case replyPending(UUID)
        case reply(UUID?)
    }

    private var floor: Floor = .free
    private var personSpeaking = false
    private var lastWordsAt: ContinuousClock.Instant?
    private var wordsOnlyOwners: Set<String> = []
    private var lineObserver: (@Sendable (SpokenLineEvent) -> Void)?
    private var lineSequence: UInt64 = 0
    private let wordsQuiet: Duration = .milliseconds(1500)
    /// A consent question answered on the island while it waits is dropped, not said after the answer.
    private var waitingOwners: [String: Int] = [:]
    private var cancelledWhileWaiting: Set<String> = []
    private var floorWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// So a reply that never ends cannot strand a `waitForPause` line.
    private let floorCeiling: Duration
    /// Played locally, never sent to a TTS engine.
    static let beatSilence: Duration = .milliseconds(300)

    public init(queue: SpeechQueue, floorCeiling: Duration = .seconds(20)) {
        self.queue = queue
        self.floorCeiling = floorCeiling
    }

    /// Reports `start`-queued lines only. `sequence` lets a reader that hops actors drop an
    /// out-of-order event.
    public func observeLines(_ observer: (@Sendable (SpokenLineEvent) -> Void)?) {
        lock.lock()
        lineObserver = observer
        lock.unlock()
    }

    private func nextLineID() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        lineSequence += 1
        return lineSequence
    }

    private func reportLine(_ make: (UInt64) -> SpokenLineEvent) {
        lock.lock()
        lineSequence += 1
        let event = make(lineSequence)
        let observer = lineObserver
        lock.unlock()
        observer?(event)
    }

    public var currentFloor: Floor {
        lock.lock(); defer { lock.unlock() }
        return floor
    }

    /// Read by tests, so they can wait for a waiter instead of sleeping.
    var floorWaiterCount: Int {
        lock.lock(); defer { lock.unlock() }
        return floorWaiters.count
    }

    /// A `waitForPause` line waits for this too, so it never cuts the person off.
    public var isPersonSpeaking: Bool {
        lock.lock(); defer { lock.unlock() }
        return personSpeaking
    }

    public func personStartedSpeaking() {
        lock.lock()
        personSpeaking = true
        lastWordsAt = nil
        lock.unlock()
    }

    /// Real words, not only sound.
    public func personSaidWords() {
        lock.lock()
        lastWordsAt = .now
        lock.unlock()
    }

    /// These owners' lines are held only while words are heard, never by sound alone; they speak
    /// after `wordsQuiet`.
    public func holdOnlyForWords(owner: String) {
        lock.lock()
        wordsOnlyOwners.insert(owner)
        lock.unlock()
    }

    public func personStoppedSpeaking() {
        lock.lock()
        personSpeaking = false
        let waiting = floor == .free ? floorWaiters : [:]
        if floor == .free { floorWaiters.removeAll() }
        lock.unlock()
        for waiter in waiting.values { waiter.resume() }
    }

    public func claimFloor(turn: UUID) { setFloor(.replyPending(turn)) }

    /// With no turn of its own it takes the claiming turn. Returns the holder for `releaseFloor(heldBy:)`.
    @discardableResult
    public func replyOpened(turn: UUID?) -> Floor {
        lock.lock()
        var owner = turn
        if owner == nil {
            switch floor {
            case let .replyPending(claimed): owner = claimed
            case let .reply(current): owner = current
            case .free: break
            }
        }
        lock.unlock()
        let next = Floor.reply(owner)
        setFloor(next)
        return next
    }

    public func releaseFloor() { setFloor(.free) }

    /// Frees only an unanswered claim (else the next waiting line waits the full ceiling). Returns whether it freed.
    @discardableResult
    public func releaseUnansweredClaim() -> Bool {
        let current = currentFloor
        guard case .replyPending = current else { return false }
        setFloor(.free, onlyIf: current)
        Trace.line("floor: freed, the turn that claimed it ended with no reply")
        return true
    }

    /// Frees only while it is still that reply's floor: a late stop must not clear the next turn's claim.
    public func releaseFloor(heldBy holder: Floor?) {
        guard let holder else { releaseFloor(); return }
        setFloor(.free, onlyIf: holder)
    }

    private func setFloor(_ next: Floor, onlyIf holder: Floor? = nil) {
        lock.lock()
        if let holder, floor != holder {
            let current = floor
            lock.unlock()
            Trace.line("floor: release by \(holder) ignored, held by \(current)")
            return
        }
        floor = next
        let opens = next == .free && !personSpeaking
        let waiting = opens ? floorWaiters : [:]
        if opens { floorWaiters.removeAll() }
        lock.unlock()
        for waiter in waiting.values { waiter.resume() }
    }

    private func takeFloorWaiter(_ id: UUID) -> CheckedContinuation<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        return floorWaiters.removeValue(forKey: id)
    }

    /// Under `lock`.
    private func wordsStopped(at now: ContinuousClock.Instant) -> Bool {
        guard let lastWordsAt else { return true }
        return now - lastWordsAt >= wordsQuiet
    }

    private func takeWordsOnlyWaiter(_ id: UUID) -> (CheckedContinuation<Void, Never>, Duration?)? {
        lock.lock(); defer { lock.unlock() }
        let now = ContinuousClock.now
        guard floorWaiters[id] != nil, floor == .free, wordsStopped(at: now),
              let waiter = floorWaiters.removeValue(forKey: id) else { return nil }
        return (waiter, lastWordsAt.map { now - $0 })
    }

    private func waitForFloor(owner: String? = nil) async {
        let id = UUID()
        let ceiling = floorCeiling
        let began = ContinuousClock.now
        var waited = false
        // Cancelled on resume: a pending long sleep stalls shorter ones under wasmtime.
        var timers: [Task<Void, Never>] = []
        defer { for timer in timers { timer.cancel() } }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            guard floor != .free || personSpeaking else {
                lock.unlock()
                continuation.resume()
                return
            }
            // A words-only owner is not held by sound alone.
            let wordsOnly = owner.map { wordsOnlyOwners.contains($0) } ?? false
            if wordsOnly, floor == .free, let owner {
                let now = ContinuousClock.now
                if lastWordsAt == nil {
                    lock.unlock()
                    Trace.line("floor: \(owner) line not held, sound only (no words heard)")
                    continuation.resume()
                    return
                }
                if wordsStopped(at: now), let last = lastWordsAt {
                    lock.unlock()
                    Trace.line("floor: \(owner) line not held, no words for \(Self.ms(now - last))ms")
                    continuation.resume()
                    return
                }
            }
            floorWaiters[id] = continuation
            let held = personSpeaking && floor == .free ? "the person" : "\(floor)"
            lock.unlock()
            waited = true
            Trace.line("floor: waiting for a pause (held by \(held))")
            if wordsOnly, let owner {
                timers.append(Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(250))
                        guard let self else { return }
                        if !self.floorWaiterPending(id) { return }
                        guard let taken = self.takeWordsOnlyWaiter(id) else { continue }
                        Trace.line("floor: \(owner) line, words stopped"
                                   + (taken.1.map { " \(Self.ms($0))ms ago" } ?? "") + ", speaking")
                        taken.0.resume()
                        return
                    }
                })
            }
            timers.append(Task { [weak self] in
                do { try await sleepWithoutStalling(for: ceiling) } catch { return }
                guard let timedOut = self?.takeFloorWaiter(id) else { return }
                Trace.line("floor: ceiling, speaking anyway")
                timedOut.resume()
            })
        }
        if waited {
            let ms = Self.ms(ContinuousClock.now - began)
            Trace.line("floor: free after \(ms)ms")
            SpeechStart.wait("floor (a notice waiting for a pause)", ms: Double(ms), op: "notice")
        }
    }

    private func floorWaiterPending(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return floorWaiters[id] != nil
    }

    private static func ms(_ duration: Duration) -> Int64 {
        let parts = duration.components
        return parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
    }

    public func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard {
        await start(utterance, as: kind).heard()
    }

    public func say(_ utterance: Utterance, as kind: SpeechKind, onPartStarted: (@Sendable (Int) -> Void)?,
                    proceed: (@Sendable () async -> Bool)?) async -> Heard {
        await start(utterance, as: kind, onPartStarted: onPartStarted, proceed: proceed).heard()
    }

    public func cancelSpeech(owner: String) async {
        _ = await cancel(owner: owner)
    }

    /// Returns once queued, not played; `heard()` waits for the audio. `startsOnPlayedAudio` waits
    /// for a played buffer.
    @discardableResult
    public func start(_ utterance: Utterance, as kind: SpeechKind,
                      ownerGeneration: UInt64? = nil,
                      onPartStarted: (@Sendable (Int) -> Void)? = nil,
                      proceed: (@Sendable () async -> Bool)? = nil,
                      startsOnPlayedAudio: Bool = false,
                      isolation: isolated (any Actor)? = #isolation) async -> Speaking {
        let parts = utterance.parts.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let speaking = Speaking(texts: parts.map(\.text), owner: utterance.owner)
        // A show-only notice is never said; whoever raised it shows it.
        if kind.urgency == .showOnly {
            for index in parts.indices { speaking.ended(index, .dropped) }
            if parts.isEmpty { speaking.playbackFinished() }
            return speaking
        }
        // Does not start inside a reply (held-nudge silence included) or while the person speaks.
        if kind.urgency == .waitForPause, !parts.isEmpty {
            if let owner = utterance.owner {
                beginWaiting(owner)
                await waitForFloor(owner: owner)
                if endWaiting(owner) {
                    Trace.line("notice: owner \(owner) cancelled while it waited for a pause — not said")
                    for index in parts.indices { speaking.ended(index, .dropped) }
                    return speaking
                }
            } else {
                await waitForFloor()
            }
        }
        // Cuts what plays and frees the floor once queued, so waiting lines go behind it. A reply still thinking keeps its claim.
        var freesFloorAfter = false
        if kind.urgency == .interrupt, !parts.isEmpty {
            await queue.interrupt()
            cutOpen { _ in true }
            if case .reply = currentFloor { freesFloorAfter = true }
            Trace.line("notice: interrupt, cut what was playing")
        }
        defer { if freesFloorAfter { releaseFloor() } }
        if let proceed, !parts.isEmpty, !(await proceed()) {
            for index in parts.indices { speaking.ended(index, .dropped) }
            return speaking
        }
        guard !parts.isEmpty else {
            speaking.playbackFinished()
            return speaking
        }
        // The beat is a local silence, never sent to TTS. A cut during it drops the words after it.
        let beats = parts.prefix { $0 == SpeechChunk.beat }.count
        let words = Array(parts.enumerated().dropFirst(beats))
        if beats > 0 {
            register(speaking)
            if let owner = utterance.owner { beginWaiting(owner) }
            try? await Task.sleep(for: Self.beatSilence)
            let ownerCancelled = utterance.owner.map { endWaiting($0) } ?? false
            if ownerCancelled || speaking.isSettled {
                Trace.line("speech beat cut owner=\(utterance.owner ?? "-") reason="
                           + (ownerCancelled ? "owner cancelled" : "speech cut") + " words_dropped=\(words.count)")
                for index in parts.indices { speaking.ended(index, .dropped) }
                return speaking
            }
            Trace.line("speech beat played locally ms=\(Self.ms(Self.beatSilence)) owner=\(utterance.owner ?? "-")"
                       + " words=\(words.count)")
            for index in 0..<beats { speaking.ended(index, .sessionPlayedOut) }
            guard !words.isEmpty else { return speaking }
        }
        let line = nextLineID()
        let lineText = words.map(\.element.text).joined(separator: " ")
        register(speaking) { [weak self] in
            self?.reportLine { .ended(line: line, sequence: $0) }
        }
        flushSaid()
        // A task-event line that finds no session open closes the one it opens; otherwise the queue stays busy.
        let opensOwnSession: Bool
        if case .taskEvent = kind { opensOwnSession = !(await queue.isPlaying) } else { opensOwnSession = false }
        var saidTexts: [String] = []
        for (index, part) in words {
            let accepted = await queue.enqueue(
                part, owner: utterance.owner, kind: kind.playback,
                onStarted: { [weak self] in
                    if speaking.partStarted(index) {
                        self?.reportLine {
                            .started(line: line, text: lineText, owner: utterance.owner, sequence: $0)
                        }
                    }
                    onPartStarted?(index)
                },
                onPlayed: { playback in speaking.report(index, playback) },
                onEnded: { end in speaking.ended(index, end) },
                ownerGeneration: ownerGeneration,
                startsOnPlayedAudio: startsOnPlayedAudio)
            if !accepted { speaking.ended(index, .dropped) }
            if accepted, let spoken = SpeechQueue.spokenText(for: part) { saidTexts.append(spoken) }
        }
        if !saidTexts.isEmpty {
            logSaid(owner: utterance.owner, kind: kind, texts: saidTexts, streamed: false)
        }
        if kind.closesReply || opensOwnSession {
            if opensOwnSession { Trace.line("task-event line closes the session it opened") }
            await queue.finishReply(
                onPlaybackFinished: { speaking.playbackFinished() },
                owner: ownerGeneration == nil ? nil : utterance.owner,
                ownerGeneration: ownerGeneration)
        }
        return speaking
    }

    private func beginWaiting(_ owner: String) {
        lock.lock(); defer { lock.unlock() }
        waitingOwners[owner, default: 0] += 1
    }

    private func endWaiting(_ owner: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        waitingOwners[owner, default: 1] -= 1
        let cancelled = cancelledWhileWaiting.contains(owner)
        if waitingOwners[owner] == 0 {
            waitingOwners[owner] = nil
            cancelledWhileWaiting.remove(owner)
        }
        return cancelled
    }

    private func markCancelledIfWaiting(_ owner: String) {
        lock.lock(); defer { lock.unlock() }
        if waitingOwners[owner] != nil { cancelledWhileWaiting.insert(owner) }
    }

    private func register(_ speaking: Speaking, onSettled: (@Sendable () -> Void)? = nil) {
        let key = ObjectIdentifier(speaking)
        lock.lock()
        open[key] = speaking
        lock.unlock()
        speaking.onSettled = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.open[key] = nil
            self.lock.unlock()
            onSettled?()
        }
    }

    private func cutOpen(where matches: (Speaking) -> Bool) {
        lock.lock()
        let cut = open.values.filter(matches)
        lock.unlock()
        for speaking in cut { speaking.cut() }
    }

    // MARK: The streamed reply

    // `SpeakerSink` keeps its own reply bookkeeping, so it uses these instead of `start`.

    public func beginReply(isolation: isolated (any Actor)? = #isolation) async {
        await queue.beginPlaybackAccounting()
    }

    /// Returns false when the queue rejected it: nothing will be said and no start fires.
    @discardableResult
    public func speak(_ chunk: SpeechChunk, owner: String? = nil, as kind: SpeechKind = .reply,
                      onStart: (@Sendable () -> Void)? = nil,
                      onStarted: (@Sendable () -> Void)? = nil,
                      onPlayed: (@Sendable (UtterancePlayback) -> Void)? = nil,
                      isolation: isolated (any Actor)? = #isolation) async -> Bool {
        let accepted = await queue.enqueue(chunk, owner: owner, kind: kind.playback,
                                           onStart: onStart, onStarted: onStarted, onPlayed: onPlayed)
        if accepted { noteSaid(chunk, owner: owner, kind: kind) }
        return accepted
    }

    // MARK: Said log

    /// Fragments are logged as one line at sentence end, owner/kind change, or reply close/cut.
    private func noteSaid(_ chunk: SpeechChunk, owner: String?, kind: SpeechKind) {
        guard let spoken = SpeechQueue.spokenText(for: chunk) else { return }
        lock.lock()
        var earlier: SaidPending?
        if let pending = saidPending, pending.owner != owner || pending.kind != kind {
            earlier = pending
            saidPending = nil
        }
        var current = saidPending ?? SaidPending(owner: owner, kind: kind, texts: [])
        current.texts.append(spoken)
        var complete: SaidPending?
        if chunk.isMidSentence {
            saidPending = current
        } else {
            saidPending = nil
            complete = current
        }
        lock.unlock()
        for item in [earlier, complete].compactMap({ $0 }) {
            logSaid(owner: item.owner, kind: item.kind, texts: item.texts, streamed: true)
        }
    }

    private func flushSaid() {
        lock.lock()
        let pending = saidPending
        saidPending = nil
        lock.unlock()
        if let pending {
            logSaid(owner: pending.owner, kind: pending.kind, texts: pending.texts, streamed: true)
        }
    }

    private func logSaid(owner: String?, kind: SpeechKind, texts: [String], streamed: Bool) {
        let text = texts.joined(separator: " ")
        SpeechTrace.said(source: Self.saidSource(owner: owner, kind: kind, text: text, streamed: streamed),
                         owner: owner, text: text, extra: queue.silent ? " silent=true" : "")
    }

    static func saidSource(owner: String?, kind: SpeechKind, text: String, streamed: Bool) -> String {
        switch owner {
        case "guide": return "guide"
        case "walk", "guide-walk": return "walk"
        default: break
        }
        if text.hasPrefix("Sending this to ") || text.hasPrefix("Moving that to ") { return "route" }
        if text == "One moment." { return "hardcoded" }
        switch kind {
        case .reply: return streamed ? "voice-model" : "reply-line"
        case .aside: return "aside"
        case .announcement: return "announcement"
        case .taskEvent: return "task-event"
        }
    }

    public func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void = {},
                            onDrained: (@Sendable () -> Void)? = nil,
                            isolation: isolated (any Actor)? = #isolation) async {
        flushSaid()
        await queue.finishReply(onPlaybackFinished: onPlaybackFinished, onDrained: onDrained)
    }

    public var lastReplyPlayedSeconds: Double? {
        get async { await queue.lastReplyPlayedSeconds }
    }

    public var openReplyPlayedSeconds: Double? {
        get async { await queue.openReplyPlayedSeconds }
    }

    // MARK: Control

    public func interrupt(isolation: isolated (any Actor)? = #isolation) async {
        await interrupt(reason: "reset")
    }

    public func interrupt(reason: String, isolation: isolated (any Actor)? = #isolation) async {
        flushSaid()
        await queue.interrupt(reason: reason)
        cutOpen { _ in true }
        releaseFloor()
    }

    /// Returns whether that cut the whole open streaming reply. Nothing settles by owner alone: the
    /// queue reports what it dropped.
    @discardableResult
    public func cancel(owner: String, isolation: isolated (any Actor)? = #isolation) async -> Bool {
        markCancelledIfWaiting(owner)
        flushSaid()
        let cutWholeReply = await queue.cancel(owner: owner)
        if cutWholeReply { cutOpen { _ in true } }
        return cutWholeReply
    }

    /// A walk step waits here before it moves the camera.
    public func waitForPause(owner: String) async {
        await waitForFloor(owner: owner)
    }

    /// Waits up to `startWithin` for the answer to start, then for a free floor held 0.5 s, since
    /// `waitForPause` returns at once before the first audio.
    @discardableResult
    public func waitForAnswerHeard(owner: String, startWithin: Duration = .seconds(10)) async
        -> (started: Bool, waitedMs: Int) {
        let began = ContinuousClock.now
        var started = false
        while ContinuousClock.now - began < startWithin {
            if currentFloor != .free || queue.isPlayingNow {
                started = true
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let ceiling = ContinuousClock.now + .seconds(120)
        var quietSince: ContinuousClock.Instant?
        while ContinuousClock.now < ceiling, !Task.isCancelled {
            await waitForFloor(owner: owner)
            if queue.isPlayingNow || currentFloor != .free || isPersonSpeaking {
                quietSince = nil
            } else if let quiet = quietSince {
                if ContinuousClock.now - quiet >= .milliseconds(500) { break }
            } else {
                quietSince = ContinuousClock.now
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return (started, Int(Self.ms(ContinuousClock.now - began)))
    }

    public func beginOwnedRun(owner: String, isolation: isolated (any Actor)? = #isolation) async -> UInt64 {
        await queue.beginOwnedRun(owner: owner)
    }

    public func waitUntilIdle(isolation: isolated (any Actor)? = #isolation) async {
        await queue.waitUntilIdle()
    }
}
