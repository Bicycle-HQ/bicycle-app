import Foundation
import Base
import RuntimeCore

/// Per-reply speech-start timing (`CANVAS_TRACE=1` only). Each mark goes to the oldest open reply
/// that lacks it.
public enum SpeechStart {
    public enum Mark: Int, Sendable { case handed = 0, sent, bytes, played }

    private struct Record {
        let op: String
        let opened: Double
        var marks: [Double?] = [nil, nil, nil, nil]
        var route: String?
        var waits: [String] = []
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var records: [Record] = []

    public static var enabled: Bool { SpeechTrace.enabled }

    public static func opened(op: String) {
        guard enabled else { return }
        let now = SpeechTrace.now()
        let stale: [Record] = lock.withLock {
            // A reply that never played within a minute is not coming back.
            let old = records.filter { now - $0.opened > 60_000 }
            records.removeAll { now - $0.opened > 60_000 }
            records.append(Record(op: op, opened: now))
            return old
        }
        for record in stale { summary(record, outcome: "never played") }
        Trace.line("speech opened op=\(op)")
    }

    public static func mark(_ mark: Mark, route: String? = nil) {
        guard enabled else { return }
        let now = SpeechTrace.now()
        let done: Record? = lock.withLock {
            // A later route on a reply already sent is a fallback; it is appended to the first.
            if let route, mark == .sent, let sent = records.lastIndex(where: { $0.marks[1] != nil && $0.marks[3] == nil }),
               let first = records[sent].route, !first.hasSuffix(route),
               !records.contains(where: { $0.marks[1] == nil }) {
                records[sent].route = first + ">" + route
            }
            guard let index = records.firstIndex(where: { $0.marks[mark.rawValue] == nil }) else { return nil }
            records[index].marks[mark.rawValue] = now
            if let route, records[index].route == nil { records[index].route = route }
            guard mark == .played else { return nil }
            return records.remove(at: index)
        }
        if let done { summary(done, outcome: nil) }
    }

    public static func wait(_ reason: String, ms: Double, op: String? = nil) {
        guard enabled else { return }
        let label: String = lock.withLock {
            let index = op.map { op in records.firstIndex { $0.op == op } } ?? records.indices.first
            guard let index else { return op ?? "-" }
            records[index].waits.append(String(format: "%@:%.0f", reason, ms))
            return records[index].op
        }
        Trace.line(String(format: "speech wait op=%@ reason=%@ ms=%.0f", label, reason, ms))
    }

    public static func cutAll(reason: String) {
        guard enabled else { return }
        let cut: [Record] = lock.withLock { defer { records.removeAll() }; return records }
        for record in cut { summary(record, outcome: "cut: \(reason)") }
    }

    private static func summary(_ record: Record, outcome: String?) {
        func span(_ from: Double?, _ to: Double?) -> String {
            guard let from, let to else { return "-" }
            return String(format: "%.0f", to - from)
        }
        let m = record.marks
        let last = m.compactMap { $0 }.last
        var line = "speech start op=\(record.op) route=\(record.route ?? "-")"
            + " opened→handed=\(span(record.opened, m[0]))"
            + " handed→sent=\(span(m[0], m[1]))"
            + " sent→bytes=\(span(m[1], m[2]))"
            + " bytes→played=\(span(m[2], m[3]))"
            + " total=\(span(record.opened, m[3] ?? (outcome == nil ? nil : last)))"
        if !record.waits.isEmpty { line += " waits=\(record.waits.joined(separator: ","))" }
        if let outcome { line += " outcome=\(outcome)" }
        Trace.line(line)
    }
}

/// Speaks utterances in order, one at a time. A generation counter makes `interrupt()` reliable: an
/// in-flight play finishes and its result is discarded.
public actor SpeechQueue: SpeechSynthesizing {
    private struct Pending {
        let id: Int
        let enqueuedAt: Double
        let chunk: SpeechChunk
        /// Lets an answered question stop its own speech without cutting an unrelated reply. `nil`: nobody can cut it.
        let owner: String?
        let kind: PlaybackKind
        let onStart: (@Sendable () -> Void)?
        let onStarted: (@Sendable () -> Void)?
        let onPlayed: (@Sendable (UtterancePlayback) -> Void)?
        let onEnded: (@Sendable (ChunkEnd) -> Void)?
    }

    /// How a chunk ended when `onPlayed` may not cover it, so no utterance waits for a report that never comes.
    public enum ChunkEnd: Sendable, Equatable {
        case dropped
        /// A player that never reports per text leaves this as the only sign it was heard.
        case sessionPlayedOut
        case sessionCut
    }

    private let player: any UtterancePlaying
    private var pending: [Pending] = []

    /// What an interruption cut. `AssistantContextAggregator` reads this to learn how much of the
    /// reply was heard, since `SpeakerSink` drops reports after a barge-in.
    public struct InterruptedSpeech: Sendable, Equatable {
        public let kind: PlaybackKind
        public let playbacks: [UtterancePlayback]

        public init(kind: PlaybackKind, playbacks: [UtterancePlayback]) {
            self.kind = kind
            self.playbacks = playbacks
        }

        public var heard: HeardEstimate? { playbacks.lazy.compactMap(\.heard).first }
    }

    /// A locked box, not actor state: a player's cancel delivers `.cut` reports synchronously inside `interrupt()`'s await.
    private final class SessionReports: @unchecked Sendable {
        let kind: PlaybackKind
        private let lock = NSLock()
        private var items: [UtterancePlayback] = []
        private var handed: [(tag: UtteranceTag, report: @Sendable (UtterancePlayback) -> Void)] = []
        private var reported: Set<Int> = []
        init(kind: PlaybackKind) { self.kind = kind }
        /// True for the first report of its utterance; a later one only feeds the played-time accounting.
        func add(_ playback: UtterancePlayback) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            items.append(playback)
            return reported.insert(playback.id).inserted
        }
        func hand(_ tag: UtteranceTag, report: @escaping @Sendable (UtterancePlayback) -> Void) {
            lock.lock()
            handed.append((tag, report))
            lock.unlock()
        }
        func drained() -> [(tag: UtteranceTag, report: @Sendable (UtterancePlayback) -> Void)] {
            lock.lock()
            defer { lock.unlock() }
            let unreported = handed.filter { !reported.contains($0.tag.id) }
            for entry in unreported { reported.insert(entry.tag.id) }
            return unreported
        }
        var all: [UtterancePlayback] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private var sessionReports: SessionReports?
    /// Everyone who closed the open session. A player keeps only the last callback, so a second
    /// `finishReply` joins this list.
    private var sessionFinishers: [@Sendable () -> Void] = []
    private var sessionDrainers: [@Sendable () -> Void] = []
    private var sessionInputClosed = false
    /// Input closed and every sample played; a chunk enqueued now opens a new session.
    private var sessionDrained = false
    /// Only a certain drain marks the reply heard whole; a drain inferred from a quiet window only lets the next reply open.
    private var sessionDrainCertain = false
    private var sessionEnds: [@Sendable (ChunkEnd) -> Void] = []
    private var lastInterruption: InterruptedSpeech?
    public private(set) var lastReplyPlayedSeconds: Double?

    /// The open reply's played seconds; a later session's end does not overwrite it. `nil` while unplayed or per-utterance.
    public private(set) var openReplyPlayedSeconds: Double?

    private enum AccountedPlayback {
        case unclaimed
        case session(Int)
        case settled
    }
    private var accounted: AccountedPlayback = .unclaimed

    private static func playedSeconds(_ reports: [UtterancePlayback]) -> Double? {
        reports.compactMap(\.heard).first?.playedSeconds
            ?? (reports.isEmpty ? nil : Double(reports.reduce(0) { $0 + $1.framesPlayed }) * 0.08)
    }

    private func settleAccounted(session generation: Int, reports: [UtterancePlayback]) {
        guard case let .session(claimed) = accounted, claimed == generation else { return }
        openReplyPlayedSeconds = Self.playedSeconds(reports)
        accounted = .settled
    }

    private struct Admission {
        let id: Int
        let enqueuedAt: Double
        let chunk: SpeechChunk
        let owner: String?
        let kind: PlaybackKind
        let onStart: (@Sendable () -> Void)?
        let once: StartOnce
        let onPlayed: (@Sendable (UtterancePlayback) -> Void)?
        let onEnded: (@Sendable (ChunkEnd) -> Void)?
        let ownerGeneration: UInt64?
        let startsOnPlayedAudio: Bool
    }

    /// Arrivals while the open session's input is closed and its audio has not drained. Bicycle
    /// refuses text after `input_text.end`, so these open the next session.
    private enum Deferred {
        case chunk(Admission)
        case finish(onPlaybackFinished: @Sendable () -> Void, onDrained: (@Sendable () -> Void)?,
                    owner: String?)
    }
    private var deferred: [Deferred] = [] {
        didSet { publishPlaying() }
    }
    private var flushing = false {
        didSet { publishPlaying() }
    }

    /// How long text may wait behind a closed session that makes no progress before that session is
    /// let go.
    private let deferredCeiling: Duration
    private let sleep: @Sendable (Duration) async -> Void
    private var deferredWatch: Task<Void, Never>?
    public static let defaultDeferredCeiling: Duration = .seconds(10)

    private var waitingForDrain: Bool { streamingReply && sessionInputClosed && !sessionDrained }

    /// A closed reply is still playing per utterance; a session opened now would play over it and cut it short.
    private var waitingForPerUtterance: Bool {
        !streamingReply && draining && replyFirstEnqueue == nil
            && player is any ReplyStreamingUtterancePlaying
    }

    public func beginPlaybackAccounting() {
        lastReplyPlayedSeconds = nil
        openReplyPlayedSeconds = nil
        accounted = .unclaimed
        (player as? any ReplyStreamingUtterancePlaying)?.resetReplyPlayback()
    }

    /// `InterruptionController` reads this so an announcement, which never passes `SpeakerSink`, can be talked over.
    public var isPlaying: Bool { draining || streamingReply || flushing || !deferred.isEmpty }

    /// Read without an actor hop on every ASR partial. Update wherever a value `isPlaying` reads changes.
    public nonisolated var isPlayingNow: Bool { playing.value }
    private nonisolated let playing = LiveFlag()

    /// The open session has drained; the interruption stage reads it as not playing.
    public nonisolated var replyDrainedNow: Bool { replyDrained.value }
    private nonisolated let replyDrained = LiveFlag()

    /// So words heard back through the speakers are not taken for the person's (`OwnSpeechEcho`).
    public nonisolated let recentSpeech = RecentSpeech(captureDelay: { IsolationClock.captureDelaySeconds })

    private func publishPlaying() {
        playing.set(isPlaying)
        recentSpeech.setPlaying(isPlaying)
    }

    public func takeLastInterruption() -> InterruptedSpeech? {
        defer { lastInterruption = nil }
        return lastInterruption
    }

    /// Whether the last `interrupt()` found nothing to cut. Read once; `false` when no interrupt has run since.
    public func takeLastInterruptFoundIdle() -> Bool {
        defer { lastInterruptFoundIdle = false }
        return lastInterruptFoundIdle
    }
    private var lastInterruptFoundIdle = false
    /// A cancellation advances the owner's token atomically with queue removal, so a suspended
    /// producer cannot append old captions.
    private var ownerGenerations: [String: UInt64] = [:]

    private func isCurrent(owner: String?, generation: UInt64?) -> Bool {
        guard let generation else { return true }
        guard let owner else { return false }
        return ownerGenerations[owner, default: 0] == generation
    }
    /// `play` returning cannot tell a cut from a play-out; `drain` reads this to report the chunk cut.
    private var currentUtteranceCut = false
    private var draining = false {
        didSet { publishPlaying() }
    }
    private var generation = 0
    private var streamingReply = false {
        didSet { publishPlaying() }
    }
    private var streamingPlayer: (any ReplyStreamingUtterancePlaying)?
    /// A cancelled reply's drain callback must never mark the next reply idle.
    private var streamingGeneration = 0
    /// A streaming session has no `drainTask`, so idle waiters for it are kept here.
    private var streamingIdleWaiters: [CheckedContinuation<Void, Never>] = []

    private var playingOwner: String?

    /// Owner of the last chunk handed to the open session.
    private var streamingTailOwner: String?

    private var utteranceCounter = 0
    private var replyFirstEnqueue: Double?
    private var replyChunkCount = 0

    /// Retained so `waitUntilIdle()` has a happens-before edge between enqueue and the player being asked to play.
    private var drainTask: Task<Void, Never>?

    /// The `said` log marks this player's lines `silent=true`, so a typed or replay reply is not read as heard.
    public nonisolated let silent: Bool

    public init(player: any UtterancePlaying, silent: Bool = false,
                deferredCeiling: Duration = SpeechQueue.defaultDeferredCeiling,
                sleep: @escaping @Sendable (Duration) async -> Void = { try? await sleepWithoutStalling(for: $0) }) {
        self.player = player
        self.silent = silent
        self.deferredCeiling = deferredCeiling
        self.sleep = sleep
    }

    public var isSpeaking: Bool { draining }

    /// Begins a new owned producer run. Only chunks carrying the returned token may enqueue until the owner is
    /// cancelled or superseded.
    public func beginOwnedRun(owner: String) -> UInt64 {
        ownerGenerations[owner, default: 0] &+= 1
        return ownerGenerations[owner, default: 0]
    }

    @discardableResult
    public func cancel(owner: String) async -> Bool {
        ownerGenerations[owner, default: 0] &+= 1
        let before = pending.count
        let dropped = pending.filter { $0.owner == owner }
        pending.removeAll { $0.owner == owner }
        for chunk in dropped { chunk.onEnded?(.dropped) }
        let droppedLater = removeDeferred(owner: owner)
        for item in droppedLater { item.onEnded?(.dropped) }
        SpeechTrace.emit(String(
            format: "CANCELLED owner=%@ dequeued=%d streaming=%@ tailOwner=%@ playing=%@",
            owner, before - pending.count, streamingReply ? "y" : "n",
            streamingTailOwner ?? "-", playingOwner ?? "-"))

        if streamingReply {
            guard streamingTailOwner == owner else { return false }
            await interrupt()
            return true
        }

        guard playingOwner == owner else { return false }
        // Not `interrupt()`: moving the generation would make the drain abandon the chunks behind this one.
        playingOwner = nil
        currentUtteranceCut = true
        await player.cancelCurrent()
        return false
    }

    public func enqueue(_ chunk: SpeechChunk, onStart: (@Sendable () -> Void)? = nil) async {
        await enqueue(chunk, owner: nil, onStart: onStart)
    }

    /// `onStarted` fires once, at the chunk's first sample; `onPlayed` once when its audio ended.
    /// Returns `false` when nothing will ever be said or reported.
    @discardableResult
    public func enqueue(_ chunk: SpeechChunk, owner: String?, kind: PlaybackKind = .reply,
                        onStart: (@Sendable () -> Void)? = nil,
                        onStarted: (@Sendable () -> Void)? = nil,
                        onPlayed: (@Sendable (UtterancePlayback) -> Void)? = nil,
                        onEnded: (@Sendable (ChunkEnd) -> Void)? = nil,
                        ownerGeneration: UInt64? = nil,
                        startsOnPlayedAudio: Bool = false) async -> Bool {
        guard isCurrent(owner: owner, generation: ownerGeneration) else { return false }
        let trimmed = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The ear filter runs here only. A mid-sentence chunk gets `Int.max`; the cap belongs to
        // whole utterances.
        guard let spoken = Self.spokenText(for: chunk) else { return false }
        if spoken != trimmed {
            SpeechTrace.emit(String(
                format: "FILTERED %d -> %d chars\n           was: %@\n           now: %@",
                trimmed.count, spoken.count,
                SpeechTrace.clamp(trimmed), SpeechTrace.clamp(spoken)))
        }

        let normalized = SpeechChunk(text: spoken, isMidSentence: chunk.isMidSentence)
        // Two signals can start the opening chunk; the first wins. Only started text can come back as echo.
        let recent = recentSpeech
        let once = StartOnce {
            recent.record(spoken)
            onStarted?()
        }

        utteranceCounter &+= 1
        let item = Admission(id: utteranceCounter, enqueuedAt: SpeechTrace.now(), chunk: normalized,
                             owner: owner, kind: kind, onStart: onStart, once: once,
                             onPlayed: onPlayed, onEnded: onEnded, ownerGeneration: ownerGeneration,
                             startsOnPlayedAudio: startsOnPlayedAudio)
        // Never into a session whose input is closed; it waits in order for that session to drain.
        if waitingForDrain || waitingForPerUtterance || flushing || !deferred.isEmpty {
            deferred.append(.chunk(item))
            SpeechTrace.emit(String(
                format: "DEFERRED #%d gen=%d — the open session's input is closed and its audio has not drained",
                item.id, streamingGeneration))
            watchDeferred()
            return true
        }
        return await admit(item)
    }

    public static func spokenText(for chunk: SpeechChunk) -> String? {
        let trimmed = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let spoken = SpokenText.filtered(
            trimmed, limit: chunk.isMidSentence ? .max : SpokenText.speechCharacterLimit)
        return spoken.isEmpty ? nil : spoken
    }

    private func admit(_ item: Admission) async -> Bool {
        let id = item.id
        let enqueuedAt = item.enqueuedAt
        let normalized = item.chunk
        let owner = item.owner
        let kind = item.kind
        let onStart = item.onStart
        let once = item.once
        let onPlayed = item.onPlayed
        let onEnded = item.onEnded
        let ownerGeneration = item.ownerGeneration
        let startsOnPlayedAudio = item.startsOnPlayedAudio
        let firstOfReply = replyFirstEnqueue == nil
        if firstOfReply {
            replyFirstEnqueue = enqueuedAt
            replyChunkCount = 0
        }
        replyChunkCount += 1

        SpeechTrace.emit(String(
            format: "ENQUEUED #%d chars=%d mid=%@ owner=%@ depth=%d replyChunk=%d",
            id, normalized.text.count, normalized.isMidSentence ? "y" : "n",
            owner ?? "-", pending.count + 1, replyChunkCount))

        // `beginReply` returning false is not an error: PocketTTS falls through to the system voice
        // while loading.
        if streamingReply, sessionDrained {
            SpeechTrace.emit(String(format: "SESSION DRAINED gen=%d — the next chunk opens a new one",
                                    streamingGeneration))
            endStreamingSession(playedThrough: sessionDrainCertain)
        }
        // A reply already playing per utterance stays there; a session for its next chunk would play over it.
        let perUtteranceReply = !streamingReply && draining && !firstOfReply
        if !streamingReply, !perUtteranceReply, let player = player as? any ReplyStreamingUtterancePlaying {
            let started = onStart
            let beginAt = SpeechTrace.now()
            // A barge-in can arrive while the player opens its session; without this snapshot every
            // later chunk is cut with 0/0 frames.
            let openingGeneration = generation
            // `kind` is chosen once per reply: a session that opened as an announcement stays one.
            let opened = await player.beginReply(kind: kind, onStart: { [id, enqueuedAt] in
                SpeechTrace.emit(String(
                    format: "FIRST SAMPLE OUT #%d %.1fms after enqueue (streaming session)",
                    id, SpeechTrace.since(enqueuedAt)))
                SpeechStart.mark(.played)
                started?()
                // A start that must mean "heard" waits for the player's per-text start (a played buffer).
                if !startsOnPlayedAudio { once.fire() }
            })
            guard openingGeneration == generation,
                  isCurrent(owner: owner, generation: ownerGeneration) else {
                // The session finished opening after the interruption: dispose of it; this text belongs to the interrupted reply.
                if opened {
                    SpeechTrace.emit(String(
                        format: "SESSION OPEN ABANDONED after %.1fms — reply was interrupted while opening",
                        SpeechTrace.since(beginAt)))
                    await player.cancelCurrent()
                }
                return false
            }
            if opened {
                replyDrained.set(false)
                sessionDrainCertain = false
                sessionReports = SessionReports(kind: kind)
                sessionFinishers.removeAll()
                sessionDrainers.removeAll()
                sessionInputClosed = false
                sessionDrained = false
                streamingPlayer = player
                streamingReply = true
                draining = true
                streamingGeneration &+= 1
                SpeechTrace.emit(String(
                    format: "SESSION OPENED gen=%d in %.1fms (reply-streaming player)",
                    streamingGeneration, SpeechTrace.since(beginAt)))
            } else {
                SpeechTrace.emit(String(
                    format: "SESSION REFUSED after %.1fms — falling through to per-utterance play",
                    SpeechTrace.since(beginAt)))
            }
        }

        if let streamingPlayer, streamingReply {
            if case .unclaimed = accounted { accounted = .session(streamingGeneration) }
            streamingTailOwner = owner
            let handOff = SpeechTrace.now()
            let tag = UtteranceTag(id: id, owner: owner, text: normalized.text)
            let collector = sessionReports
            if let onEnded { sessionEnds.append(onEnded) }
            let recent = recentSpeech
            let played: @Sendable (UtterancePlayback) -> Void = { playback in
                recent.cut(playback)
                let first = collector?.add(playback) ?? true
                SpeechTrace.played(playback)
                if first { onPlayed?(playback) }
            }
            if let onPlayed { collector?.hand(tag, report: onPlayed) }
            await streamingPlayer.enqueueReply(normalized, tag: tag, onStarted: { once.fire() }, onPlayed: played)
            SpeechTrace.emit(String(
                format: "HANDED #%d to session in %.1fms", id, SpeechTrace.since(handOff)))
            SpeechStart.mark(.handed)
            return true
        }

        if case .unclaimed = accounted { accounted = .settled }
        pending.append(Pending(id: id, enqueuedAt: enqueuedAt, chunk: normalized,
                               owner: owner, kind: kind, onStart: onStart,
                               onStarted: { once.fire() },
                               onPlayed: onPlayed, onEnded: onEnded))
        guard !draining else { return true }
        draining = true
        drainTask = Task { await self.drain(generation) }
        return true
    }

    /// Closes the reply's streaming session; scheduled frames keep playing, so barge-in can still
    /// cut them. `onDrained` fires once all audio has played.
    @discardableResult
    public func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void = {},
                            onDrained: (@Sendable () -> Void)? = nil,
                            owner: String? = nil, ownerGeneration: UInt64? = nil) async -> Bool {
        guard isCurrent(owner: owner, generation: ownerGeneration) else { return false }
        // A close behind deferred text closes that text's session.
        if flushing || !deferred.isEmpty {
            deferred.append(.finish(onPlaybackFinished: onPlaybackFinished, onDrained: onDrained,
                                    owner: ownerGeneration == nil ? nil : owner))
            SpeechTrace.emit("REPLY INPUT CLOSE DEFERRED — it closes the session the deferred text opens")
            watchDeferred()
            return true
        }
        await closeReply(onPlaybackFinished: onPlaybackFinished, onDrained: onDrained)
        return true
    }

    private func closeReply(onPlaybackFinished: @escaping @Sendable () -> Void,
                            onDrained: (@Sendable () -> Void)?) async {
        if streamingReply, sessionInputClosed {
            SpeechTrace.emit(String(
                format: "REPLY INPUT CLOSED gen=%d again — told with the first close", streamingGeneration))
            sessionFinishers.append(onPlaybackFinished)
            if let onDrained {
                if sessionDrained { onDrained() } else { sessionDrainers.append(onDrained) }
            }
            return
        }
        guard streamingReply, let streamingPlayer else {
            let finished = onPlaybackFinished
            let onPlaybackFinished: @Sendable () -> Void
            if let onDrained {
                onPlaybackFinished = { onDrained(); finished() }
            } else {
                onPlaybackFinished = finished
            }
            // A conventional player has no reply-wide drain signal.
            SpeechTrace.emit(String(
                format: "REPLY INPUT CLOSED (no session) chunks=%d depth=%d",
                replyChunkCount, pending.count))
            replyFirstEnqueue = nil
            replyChunkCount = 0
            let completionGeneration = generation
            Task { [weak self] in
                await self?.conventionalPlaybackFinished(generation: completionGeneration,
                                                         onPlaybackFinished: onPlaybackFinished)
            }
            return
        }
        SpeechTrace.emit(String(
            format: "REPLY INPUT CLOSED gen=%d chunks=%d — audio tail still draining",
            streamingGeneration, replyChunkCount))
        let replyGeneration = streamingGeneration
        sessionInputClosed = true
        sessionFinishers.append(onPlaybackFinished)
        if let onDrained { sessionDrainers.append(onDrained) }
        await streamingPlayer.finishReply(onPlaybackFinished: { [weak self] in
            Task { await self?.streamingPlaybackFinished(generation: replyGeneration) }
        }, onDrained: { [weak self] in
            Task { await self?.streamingDrained(generation: replyGeneration) }
        })
    }

    private func streamingDrained(generation: Int) async {
        guard streamingReply, generation == streamingGeneration, !sessionDrained else { return }
        sessionDrained = true
        let reports = sessionReports?.all ?? []
        if !reports.isEmpty {
            lastReplyPlayedSeconds = reports.compactMap(\.heard).first?.playedSeconds
                ?? Double(reports.reduce(0) { $0 + $1.framesPlayed }) * 0.08
        }
        let certain = streamingPlayer?.lastDrainWasCertain ?? true
        sessionDrainCertain = certain
        SpeechTrace.emit(String(format: "PLAYBACK DRAINED gen=%d%@ — the player has not closed it yet", generation,
                                certain ? "" : " (inferred from a quiet window, not confirmed)"))
        if certain {
            replyDrained.set(true)
            // A drain inferred from a quiet window may be a server stall, so only a certain drain reports chunks played through.
            reportPlayedThrough(generation: generation, at: "drain")
        }
        let drained = sessionDrainers
        sessionDrainers.removeAll()
        for callback in drained { callback() }
        if !deferred.isEmpty, streamingReply, generation == streamingGeneration {
            endStreamingSession(playedThrough: sessionDrainCertain)
            await flushDeferred()
        }
    }

    private func reportPlayedThrough(generation: Int, at moment: String) {
        for entry in sessionReports?.drained() ?? [] {
            SpeechTrace.emit(String(format: "PLAYED THROUGH #%d at %@ gen=%d", entry.tag.id, moment, generation))
            entry.report(UtterancePlayback(tag: entry.tag, outcome: .complete, isEstimated: true))
        }
    }

    private func flushDeferred() async {
        guard !flushing else { return }
        flushing = true
        while !deferred.isEmpty, !waitingForDrain, !waitingForPerUtterance {
            switch deferred.removeFirst() {
            case let .chunk(item):
                guard isCurrent(owner: item.owner, generation: item.ownerGeneration) else {
                    item.onEnded?(.dropped)
                    continue
                }
                SpeechStart.wait("deferred behind a closed session", ms: SpeechTrace.since(item.enqueuedAt))
                if !(await admit(item)) { item.onEnded?(.dropped) }
            case let .finish(onPlaybackFinished, onDrained, _):
                await closeReply(onPlaybackFinished: onPlaybackFinished, onDrained: onDrained)
            }
        }
        flushing = false
        watchDeferred()
        resumeStreamingIdleWaiters()
    }

    private func watchDeferred() {
        guard deferredWatch == nil, !deferred.isEmpty, waitingForDrain else { return }
        let watched = streamingGeneration
        let progress = sessionProgress
        let ceiling = deferredCeiling
        let sleep = sleep
        deferredWatch = Task { [weak self] in
            await sleep(ceiling)
            await self?.deferredCeilingReached(generation: watched, progress: progress)
        }
    }

    private struct SessionProgress: Equatable {
        let reports: Int
        let playedSeconds: Double?
    }

    private var sessionProgress: SessionProgress {
        SessionProgress(reports: sessionReports?.all.count ?? 0,
                        playedSeconds: streamingPlayer?.playedReplySeconds)
    }

    private func deferredCeilingReached(generation watched: Int, progress: SessionProgress) async {
        deferredWatch = nil
        guard !deferred.isEmpty, waitingForDrain, streamingGeneration == watched else {
            watchDeferred()
            return
        }
        let now = sessionProgress
        guard now == progress else {
            watchDeferred()
            return
        }
        SpeechTrace.emit(String(
            format: "DEFERRED CEILING gen=%d — the closed session played no audio in %@; cancelled as cut, %d waiting go on",
            watched, "\(deferredCeiling)", deferred.count))
        Trace.line("speech queue: closed session gen=\(watched) never drained; let go after \(deferredCeiling)")
        await player.cancelCurrent()
        guard streamingReply, streamingGeneration == watched else { return }
        endStreamingSession(end: .sessionCut)
        await flushDeferred()
    }

    private func removeDeferred(owner: String) -> [Admission] {
        var removed: [Admission] = []
        deferred.removeAll { entry in
            switch entry {
            case let .chunk(item) where item.owner == owner:
                removed.append(item)
                return true
            case let .finish(_, _, finishOwner): return finishOwner == owner
            default: return false
            }
        }
        return removed
    }

    private func conventionalPlaybackFinished(generation mine: Int,
                                             onPlaybackFinished: @escaping @Sendable () -> Void) async {
        await waitUntilIdle()
        guard generation == mine else { return }
        onPlaybackFinished()
    }

    private func streamingPlaybackFinished(generation: Int) async {
        guard streamingReply, generation == streamingGeneration else {
            SpeechTrace.emit(String(
                format: "PLAYBACK FINISHED gen=%d IGNORED (stale — current gen=%d)",
                generation, streamingGeneration))
            return
        }
        SpeechTrace.emit(String(
            format: "PLAYBACK FINISHED gen=%d chunks=%d total=%.1fms",
            generation, replyChunkCount, SpeechTrace.since(replyFirstEnqueue ?? SpeechTrace.now())))
        endStreamingSession(playedThrough: true)
        if !deferred.isEmpty { await flushDeferred() }
    }

    /// The drained and finished callbacks can arrive in either order.
    private func endStreamingSession(end chunkEnd: ChunkEnd = .sessionPlayedOut, playedThrough: Bool = false) {
        if playedThrough, chunkEnd == .sessionPlayedOut {
            reportPlayedThrough(generation: streamingGeneration, at: "session end")
        }
        replyFirstEnqueue = nil
        replyChunkCount = 0
        streamingReply = false
        streamingPlayer = nil
        streamingTailOwner = nil
        let reports = sessionReports?.all ?? []
        lastReplyPlayedSeconds = Self.playedSeconds(reports)
        settleAccounted(session: streamingGeneration, reports: reports)
        sessionReports = nil
        let ends = sessionEnds
        sessionEnds.removeAll()
        let drained = sessionDrainers
        let finished = sessionFinishers
        sessionDrainers.removeAll()
        sessionFinishers.removeAll()
        sessionInputClosed = false
        sessionDrained = false
        sessionDrainCertain = false
        replyDrained.set(false)
        draining = false
        for end in ends { end(chunkEnd) }
        resumeStreamingIdleWaiters()
        for callback in drained { callback() }
        for callback in finished { callback() }
    }

    /// For tests. Loops because an `interrupt()` plus a new `enqueue` can start a newer drain while awaiting.
    public func waitUntilIdle() async {
        // `finishReply` closes input before the PCM has played; waiting keeps an announcement out of that closing session.
        while streamingReply || flushing || !deferred.isEmpty {
            await withCheckedContinuation { continuation in
                streamingIdleWaiters.append(continuation)
            }
        }
        while let task = drainTask {
            await task.value
            guard drainTask == task else { continue }
            drainTask = nil
            return
        }
    }

    public func interrupt() async {
        await interrupt(reason: "reset")
    }

    public func interrupt(reason: String) async {
        // A certainly drained session was heard whole, so it is ended, not cut.
        let drainedSession = streamingReply && sessionDrained && sessionDrainCertain
        SpeechTrace.emit(String(
            format: "INTERRUPTED reason=%@ dropped=%d streaming=%@ playing=%@%@",
            reason, pending.count, streamingReply ? "y" : "n", playingOwner ?? "-",
            drainedSession ? " drained=y" : ""))
        replyFirstEnqueue = nil
        replyChunkCount = 0
        let session = streamingReply ? sessionReports : nil
        let cutSession = drainedSession ? nil : session
        let cutGeneration = streamingGeneration
        lastInterruptFoundIdle = drainedSession
            ? pending.isEmpty && deferred.isEmpty
            : !streamingReply && !draining && pending.isEmpty && playingOwner == nil && deferred.isEmpty
        replyDrained.set(false)
        sessionReports = nil
        lastInterruption = nil
        deferredWatch?.cancel()
        deferredWatch = nil
        generation &+= 1
        let dropped = pending
        let droppedLater = deferred.compactMap { entry -> Admission? in
            if case let .chunk(item) = entry { return item }
            return nil
        }
        deferred.removeAll()
        let cutEnds = sessionEnds
        sessionEnds.removeAll()
        // A cut session's closers are dropped, not told.
        sessionFinishers.removeAll()
        sessionDrainers.removeAll()
        sessionInputClosed = false
        sessionDrained = false
        sessionDrainCertain = false
        pending.removeAll()
        draining = false
        playingOwner = nil
        currentUtteranceCut = true
        streamingReply = false
        streamingPlayer = nil
        streamingTailOwner = nil
        streamingGeneration &+= 1
        // `drainTask` stays set: `waitUntilIdle()` must await the interrupted drain's in-flight `play`.
        await player.cancelCurrent()
        if let cutSession {
            lastInterruption = InterruptedSpeech(kind: cutSession.kind, playbacks: cutSession.all)
            settleAccounted(session: cutGeneration, reports: cutSession.all)
        } else if drainedSession, let session {
            settleAccounted(session: cutGeneration, reports: session.all)
        }
        // After the player's cancel, so a part it reported as cut is already settled.
        for chunk in dropped { chunk.onEnded?(.dropped) }
        for item in droppedLater { item.onEnded?(.dropped) }
        for end in cutEnds { end(drainedSession ? .sessionPlayedOut : .sessionCut) }
        resumeStreamingIdleWaiters()
    }

    private func drain(_ mine: Int) async {
        while mine == generation, !pending.isEmpty {
            let next = pending.removeFirst()
            playingOwner = next.owner
            // `waited` is queueing delay only; engine time shows in `took`.
            SpeechTrace.emit(String(
                format: "PLAY START #%d waited=%.1fms depth=%d owner=%@",
                next.id, SpeechTrace.since(next.enqueuedAt), pending.count, next.owner ?? "-"))
            let playAt = SpeechTrace.now()
            currentUtteranceCut = false
            SpeechStart.mark(.handed)
            await player.play(next.chunk, kind: next.kind,
                              onStart: { [id = next.id, enqueuedAt = next.enqueuedAt] in
                SpeechTrace.emit(String(
                    format: "FIRST SAMPLE OUT #%d %.1fms after enqueue (per-utterance)",
                    id, SpeechTrace.since(enqueuedAt)))
                SpeechStart.mark(.played)
                next.onStart?()
                next.onStarted?()
            })
            SpeechTrace.emit(String(
                format: "PLAY DONE #%d took=%.1fms depth=%d", next.id,
                SpeechTrace.since(playAt), pending.count))
            let cut = currentUtteranceCut || mine != generation
            let playback = UtterancePlayback(
                tag: UtteranceTag(id: next.id, owner: next.owner, text: next.chunk.text),
                outcome: cut ? .cut : .complete)
            SpeechTrace.played(playback)
            next.onPlayed?(playback)
        }
        // Only the current generation may clear these; a late interrupted drain must not mark a fresh one idle.
        if mine == generation {
            playingOwner = nil
            draining = false
            if !deferred.isEmpty { await flushDeferred() }
        }
    }

    private func resumeStreamingIdleWaiters() {
        let waiters = streamingIdleWaiters
        streamingIdleWaiters.removeAll(keepingCapacity: true)
        for waiter in waiters { waiter.resume() }
    }
}

public protocol AvailabilityReportingPlayer: UtterancePlaying {
    /// Never blocks: `false` while models load, so a caller can fall back instead of stalling.
    var isReady: Bool { get async }
    /// Starts preparing if not already. Idempotent; returns immediately.
    func warmUp()
}

/// Fires a chunk's start at most once. May be called from an audio callback thread, hence the lock.
final class StartOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable () -> Void)?

    init(_ callback: @escaping @Sendable () -> Void) { self.callback = callback }

    func fire() {
        lock.lock()
        let pending = callback
        callback = nil
        lock.unlock()
        pending?()
    }
}
