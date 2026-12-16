import Foundation
import Base
import RuntimeCore

/// An actor: a real implementation holds per-turn mutable model state.
public protocol StreamingTranscribing: Actor {
    /// Lets the hands-free path make Talk's preparation progress truthful.
    func prepare() async throws

    /// Throws only on a genuine model failure, never for "no speech yet".
    func append(_ audio: CapturedAudio) async throws

    /// May revise earlier words; backs `InterimTranscriptionFrame`.
    func volatileTranscript() async -> String

    /// Whitespace-only is a legitimate answer, not a throw.
    func confirmTranscript() async throws -> String

    /// A recogniser that can flush its open turn does so and returns true; local ones return false.
    /// `silence` is the trailing silence at turn end.
    func finalizeTurn(operationID: UUID, silence: TimeInterval?) async -> Bool

    /// True when the recogniser itself closed a turn on a sentence end with nothing newer open; local ones return false.
    func providerEndedTurn() async -> Bool

    /// True when the recogniser ended the turn early and may resume it (Flux `EagerEndOfTurn`); local recognisers return false.
    func turnEndIsSpeculative() async -> Bool

    /// Called from `interrupted(push:)` so a new turn never inherits a cut-off one.
    func reset() async
}

public extension StreamingTranscribing {
    func prepare() async throws {}
    func finalizeTurn(operationID: UUID, silence: TimeInterval?) async -> Bool { false }
    func providerEndedTurn() async -> Bool { false }
    func turnEndIsSpeculative() async -> Bool { false }
}

/// Whitespace-only confirmation emits `OutcomeFrame(.idle)` and no transcript; a throw emits `.failed` with a non-empty reason.
public actor ASRProcessor: FrameProcessor, AudioPathEnd {
    private let transcriber: any StreamingTranscribing

    /// `handleAudio` suspends in `transcriber.append` and can resume after an interruption's reset; the token skips acting on that result.
    private var turnToken = UUID()
    /// Stable across one spoken turn's partials and final; `turnToken` only invalidates suspended work.
    private var operationID = UUID()

    /// One failure per turn: a dead session throws on every chunk.
    private var hasReportedFailure = false

    /// Here because only this node has the audio, the partial, and whether a reply was playing.
    private var meter: NearEndLevelMeter

    /// Observational only.
    private var isReplyPlaying = false

    /// `nil` unless `CANVAS_TRACE=1`; injectable so tests and `VoiceCheck` read summaries as values.
    private let onNearEndLevel: (@Sendable (NearEndLevelSummary) -> Void)?

    /// The final words go out as soon as confirmed, so the final Jev call starts at once.
    private var onFinalWords: (@Sendable (String, UUID) async -> Void)?

    public func setOnFinalWords(_ hook: (@Sendable (String, UUID) async -> Void)?) {
        onFinalWords = hook
    }

    /// An empty final over speech-bearing audio is not noise.
    private var onUnheardSpeech: (@Sendable (UUID) async -> Void)?
    private var audioDiagnostics: (@Sendable () -> String)?

    public func setUnheardSpeech(diagnostics: (@Sendable () -> String)?,
                                 onUnheard: (@Sendable (UUID) async -> Void)?) {
        audioDiagnostics = diagnostics
        onUnheardSpeech = onUnheard
    }

    /// A guess (several seconds at -22 to -32 dBFS); a cough or a door is shorter.
    static let unheardSpeechSeconds: Double = 0.3

    private var turnAudio = ASRTurnAudio()
    private var replyEndedAt: TimeInterval?

    public init(
        transcriber: any StreamingTranscribing,
        levelWindow: Int = 10,
        onNearEndLevel: (@Sendable (NearEndLevelSummary) -> Void)? = nil
    ) {
        self.transcriber = transcriber
        self.meter = NearEndLevelMeter(window: levelWindow)
        if let onNearEndLevel {
            self.onNearEndLevel = onNearEndLevel
        } else if ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1" {
            self.onNearEndLevel = { summary in
                // Same uptime clock as `farEnd` and `bargeIn decide`.
                let t = Int(ProcessInfo.processInfo.systemUptime * 1000)
                FileHandle.standardError.write(Data("[canvas frame] t=\(t) \(summary.line)\n".utf8))
            }
        } else {
            self.onNearEndLevel = nil
        }
    }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case let audio as AudioFrame:
            await handleAudio(audio, push: push)
            return .pass

        case let started as UserStartedSpeakingFrame:
            vadTurnOpen = true
            endedBeforeVAD = false
            // While Bicycle speaks, mic level alone is mostly its own echo: the start is held until words arrive.
            if isReplyPlaying || speechPlaying?() == true {
                heldStart = started
                return .consumed
            }
            heldStart = nil
            await openPersonTurn(push: push)
            return .pass

        // Observational: the same level means different things with and without a reply playing.
        case is TTSStartedFrame:
            isReplyPlaying = true
            return .pass

        case is TTSStoppedFrame:
            isReplyPlaying = false
            replyEndedAt = ProcessInfo.processInfo.systemUptime
            return .pass

        case let turnEnd as UserStoppedSpeakingFrame:
            // Forwarded before acting: the frame that causes a cascade must precede it, or `TraceProcessor` stamps the turn late.
            vadTurnOpen = false
            personTurnOpen = false
            if heldStart != nil {
                heldStart = nil
                let heard = await transcriber.volatileTranscript()
                if heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Trace.line("turn dropped: sound only while Bicycle was speaking, no words heard")
                    backstop.turnEnded(partial: heard)
                    return .consumed
                }
                await push(UserStartedSpeakingFrame())
            }
            // The recogniser already ended this speech; the VAD's stop ends a turn only if more words came.
            if endedBeforeVAD {
                endedBeforeVAD = false
                let after = await transcriber.volatileTranscript()
                if after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Trace.line("turn end vad ignored: the recogniser already ended this speech")
                    return .consumed
                }
            }
            await push(turnEnd)
            await handleTurnEnd(silence: turnEnd.silenceSeconds, push: push)
            return .consumed

        default:
            return .pass
        }
    }

    /// Can interleave with the old turn's `process`; `turnToken` handles that.
    public func interrupted(push: Push) async {
        // Minted before the await, so a suspended `handleAudio` sees it on resume.
        turnToken = UUID()
        operationID = UUID()
        hasReportedFailure = false
        // A level window must not straddle a barge-in.
        meter.reset()
        isReplyPlaying = false
        backstop = FrozenPartialBackstop()
        lastPartial = ""
        heardStartedAt = nil
        bargeInWords = nil
        turnAudio = ASRTurnAudio()
        endedBeforeVAD = false
        heldStart = nil
        personTurnOpen = false
        await transcriber.reset()
    }

    /// A barge-in keeps the session: the warm session already decoded the interrupting words, which
    /// AEC damages for a cold replay. No new `turnToken`: it is the same utterance.
    public func interrupted(reason: InterruptionReason, push: Push) async {
        guard reason == .bargeIn else {
            await interrupted(push: push)
            return
        }
        hasReportedFailure = false
        // A barge-in is the person speaking.
        await openPersonTurn(push: push)
        // A barge-in's `TTSStoppedFrame` may never arrive.
        isReplyPlaying = false
        backstop.quietSeconds = 0
        // Kept for the same speech's turn end, in case the final lost them.
        let heard = lastPartial.trimmingCharacters(in: .whitespacesAndNewlines)
        if !heard.isEmpty { bargeInWords = heard }
    }

    private var lastPartial = ""

    /// Carried on the partials and the final for the own-speech check.
    private var heardStartedAt: Date?

    /// Diagnostic only.
    private var vadTurnOpen = false
    private var lastPartialLog: (chars: Int, at: ContinuousClock.Instant)?

    /// At most every 200 ms, never more than 40 characters of text.
    private func logPartial(_ text: String, operationID: UUID) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if lastPartialLog != nil, !lastPartial.isEmpty {
                Trace.line("asr ws partial cleared op=\(operationID.uuidString.prefix(8))")
            }
            lastPartialLog = nil
            return
        }
        let now = ContinuousClock.now
        if let last = lastPartialLog,
           last.chars == trimmed.count || now - last.at < .milliseconds(200) {
            return
        }
        lastPartialLog = (trimmed.count, now)
        let flat = trimmed.replacingOccurrences(of: "\n", with: " ")
        let snippet = String(flat.prefix(40)) + (flat.count > 40 ? "…" : "")
        Trace.line("asr ws partial op=\(operationID.uuidString.prefix(8)) chars=\(trimmed.count)"
                   + " text=\"\(snippet)\" vad_turn_open=\(vadTurnOpen) reply_playing=\(isReplyPlaying)")
    }
    /// Held until the next committed turn end (the same speech); any other interruption discards them.
    private var bargeInWords: String?

    /// `nil` when the final already begins with or contains them. Compared lowercased, letters and digits only.
    static func joinBargeInWords(_ kept: String, final: String) -> String? {
        func words(_ text: String) -> [String] {
            text.lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
        }
        let keptWords = words(kept)
        let finalWords = words(final)
        guard let first = keptWords.first, !finalWords.isEmpty else { return nil }
        if finalWords.first == first { return nil }
        if finalWords.count >= keptWords.count {
            for start in 0...(finalWords.count - keptWords.count)
            where Array(finalWords[start..<(start + keptWords.count)]) == keptWords {
                return nil
            }
        }
        return kept + " " + final.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func handleAudio(_ audio: AudioFrame, push: Push) async {
        let tokenAtEntry = turnToken
        let operationAtEntry = operationID
        let samples = audio.audio.samples.count
        MicChainDiag.asrIn(samples: samples)
        let appendStart = uptimeNanoseconds()
        do {
            try await transcriber.append(audio.audio)
            MicChainDiag.asrDone(samples: samples,
                                 ms: Double(uptimeNanoseconds() &- appendStart) / 1e6, failed: false)
        } catch {
            MicChainDiag.asrDone(samples: samples,
                                 ms: Double(uptimeNanoseconds() &- appendStart) / 1e6, failed: true)
            guard turnToken == tokenAtEntry else { return }
            await emitFailure(error, push: push)
            return
        }
        // An interruption reset the session during `append`; this partial belongs to a talked-over turn.
        guard turnToken == tokenAtEntry, operationID == operationAtEntry else { return }
        turnAudio.observe(audio.audio, replyPlaying: isReplyPlaying)

        let volatile = await transcriber.volatileTranscript()
        guard turnToken == tokenAtEntry, operationID == operationAtEntry else { return }

        // Pushed both ways: upstream reaches `InterruptionController`'s gate, downstream feeds the
        // UI's live text. Skipped when nothing is listening.
        if let onNearEndLevel {
            let rms = NearEndLevelMeter.rms(of: audio.audio.samples)
            if let summary = meter.observe(
                rms: rms, partial: volatile, isReplyPlaying: isReplyPlaying) {
                onNearEndLevel(summary)
            }
        }

        let hasWords = !volatile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let started = heldStart, hasWords {
            heldStart = nil
            await openPersonTurn(push: push)
            await push(started)
        }

        logPartial(volatile, operationID: operationAtEntry)
        if volatile != lastPartial { ReplayInput.line("partial", text: volatile) }
        lastPartial = volatile
        if hasWords, heardStartedAt == nil { heardStartedAt = Date() }
        if !hasWords { heardStartedAt = nil }
        let startedAt = heardStartedAt
        await push(InterimTranscriptionFrame(text: volatile, operationID: operationAtEntry, startedAt: startedAt))
        await push(InterimTranscriptionFrame(text: volatile, operationID: operationAtEntry, startedAt: startedAt),
                   .upstream)
        if personTurnOpen, hasWords, volatile != captionText {
            captionText = volatile
            await push(StateFrame(state: .hearing(volatile)))
        }

        // When the recogniser ended the speech with words, the turn ends now, unless Bicycle is speaking outside a VAD turn (echo).
        if hasWords, vadTurnOpen || !(isReplyPlaying || speechPlaying?() == true),
           await transcriber.providerEndedTurn() {
            guard turnToken == tokenAtEntry, operationID == operationAtEntry else { return }
            Trace.line("turn end recogniser: end of turn with words, vad_turn_open=\(vadTurnOpen)")
            ReplayInput.line("recogniser_end")
            let turnEnd = UserStoppedSpeakingFrame(
                reason: .silence,
                decisionReason: "the recogniser ended the turn",
                silenceSeconds: nil)
            endedBeforeVAD = vadTurnOpen
            personTurnOpen = false
            await push(turnEnd)
            await handleTurnEnd(silence: nil, push: push)
            return
        }

        if backstop.observe(partial: volatile, samples: audio.audio.samples,
                            sampleRate: audio.audio.sampleRate) {
            let quiet = backstop.quietSeconds
            Trace.line("turn end backstop: partial unchanged over \(String(format: "%.2f", quiet)) s of quiet audio")
            let turnEnd = UserStoppedSpeakingFrame(
                reason: .silence,
                decisionReason: "the partial stopped changing over quiet audio",
                silenceSeconds: quiet)
            vadTurnOpen = false
            personTurnOpen = false
            await push(turnEnd)
            await handleTurnEnd(silence: quiet, push: push)
        }
    }

    /// Two 160 ms chunks with 50 % overlap: a word at a chunk edge appears only after the next.
    static let connectiveGraceMilliseconds = 320

    /// Longer than `TurnDetectionTuning.maximumSilence` (2.5 s) plus the final wait (0.5 s), so it acts only when no turn end is coming.
    public static let frozenPartialBackstopSeconds: TimeInterval = 4.0
    /// Speech sat at -33 dBFS mean; the stuck silent tail at -71..-114 dBFS, single chunks up to -47.6.
    public static let frozenPartialQuietDBFS: Float = -45

    struct FrozenPartialBackstop {
        var partial = ""
        var quietSeconds: TimeInterval = 0
        /// The same words never end a second turn.
        var settled = ""

        mutating func observe(partial text: String, samples: [Float], sampleRate: Double) -> Bool {
            // New words release the settled text.
            if !settled.isEmpty, text != settled { settled = "" }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, text != settled else {
                partial = text
                quietSeconds = 0
                return false
            }
            guard text == partial else {
                partial = text
                quietSeconds = 0
                return false
            }
            let level = NearEndLevelMeter.decibels(rms: NearEndLevelMeter.rms(of: samples))
            guard level <= ASRProcessor.frozenPartialQuietDBFS, sampleRate > 0 else {
                quietSeconds = 0
                return false
            }
            quietSeconds += Double(samples.count) / sampleRate
            return quietSeconds >= ASRProcessor.frozenPartialBackstopSeconds
        }

        mutating func turnEnded(partial text: String) {
            settled = text
            partial = text
            quietSeconds = 0
        }
    }

    private var backstop = FrozenPartialBackstop()

    /// So the VAD's later stop for the same speech is not a second turn.
    private var endedBeforeVAD = false

    /// Forwarded at the first partial with words, or dropped with its stop.
    private var heldStart: UserStartedSpeakingFrame?

    /// The one owner of "the person's turn is open": only then do partials reach the caption.
    private var personTurnOpen = false
    private var captionText = ""

    /// The caption state goes straight to the tail, so it never waits behind a reply.
    private func openPersonTurn(push: Push) async {
        guard !personTurnOpen else { return }
        personTurnOpen = true
        captionText = ""
        await push(StateFrame(state: .hearing("")))
    }

    /// Announcements and tour lines send no `TTSStartedFrame`.
    private var speechPlaying: (@Sendable () -> Bool)?

    public func setSpeechPlaying(_ probe: (@Sendable () -> Bool)?) {
        speechPlaying = probe
    }

    private func handleTurnEnd(silence: TimeInterval?, push: Push) async {
        let stoppedAt = TurnTiming.now()
        let tokenAtEntry = turnToken
        let operationAtEntry = operationID
        hasReportedFailure = false

        // Text ending on a connective gets one more EOU window. A recogniser that finalizes on
        // request skips the grace: its lagging partial would wait forever.
        let partial = await transcriber.volatileTranscript()
        guard turnToken == tokenAtEntry else { return }
        backstop.turnEnded(partial: partial)
        let finalizes = await transcriber.finalizeTurn(operationID: operationAtEntry, silence: silence)
        guard turnToken == tokenAtEntry else { return }
        if !finalizes, SpokenSentence.endsOnAConnective(partial) {
            try? await Task.sleep(for: .milliseconds(Self.connectiveGraceMilliseconds))
            guard turnToken == tokenAtEntry else { return }
            let afterGrace = await transcriber.volatileTranscript()
            guard turnToken == tokenAtEntry else { return }
            guard afterGrace == partial else { return }
        }

        // Read before the confirm, which closes the eager end it reports.
        let speculative = await transcriber.turnEndIsSpeculative()
        guard turnToken == tokenAtEntry else { return }
        var confirmed: String
        do {
            confirmed = try await transcriber.confirmTranscript()
        } catch {
            guard turnToken == tokenAtEntry else { return }
            await emitFailure(error, push: push)
            return
        }
        guard turnToken == tokenAtEntry else { return }

        // Kept words are used here or not at all; an empty final keeps nothing.
        let kept = bargeInWords
        bargeInWords = nil
        lastPartial = ""
        let startedAt = heardStartedAt
        heardStartedAt = nil
        if let kept, let joined = Self.joinBargeInWords(kept, final: confirmed) {
            Trace.line("barge-in kept words=\"\(kept)\" final=\"\(joined)\"")
            confirmed = joined
        }

        let audio = turnAudio
        turnAudio = ASRTurnAudio()
        if confirmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Trace.line("voice asr empty op=\(operationAtEntry) partial_chars=\(partial.count)"
                       + " finalized=\(finalizes) confirm_ms=\(Int((TurnTiming.now() - stoppedAt) * 1_000))")
            SealedSpeechTurns.seal(operationAtEntry)
            operationID = UUID()
            await emptyFinal(audio, operation: operationAtEntry)
            // Sound but no words: not a failure; `.idle` renders as nothing.
            await push(OutcomeFrame(outcome: .idle))
            await push(StateFrame(state: .listening))
            return
        }

        // From here a late partial of this turn is old speech.
        SealedSpeechTurns.seal(operationAtEntry)
        operationID = UUID()
        Trace.line("voice asr op=\(operationAtEntry) final=\(confirmed)")
        ReplayInput.line("final", text: confirmed)
        TurnStages.stamp("asr_final", operationAtEntry)
        // Not on a speculative end: the early call raced the interruption that cancels it.
        if let onFinalWords, !speculative {
            // Captured by value: a captured `var` cannot be sent to a task.
            Task { [confirmed] in await onFinalWords(confirmed, operationAtEntry) }
        }
        // The time travels ahead of the transcript, which reaches the tail only after the reply.
        await push(FinalTranscriptTimeFrame(operationID: operationAtEntry, stoppedAt: stoppedAt,
                                            at: TurnTiming.now()))
        await push(TranscriptionFrame(text: confirmed, operationID: operationAtEntry, startedAt: startedAt))
    }

    /// With speech energy, the audio is saved and Bicycle says it did not catch it; else idle.
    private func emptyFinal(_ audio: ASRTurnAudio, operation: UUID) async {
        let heard = audio.loudSeconds >= Self.unheardSpeechSeconds
        let sinceReply = replyEndedAt.map { String(Int((ProcessInfo.processInfo.systemUptime - $0) * 1_000)) } ?? "none"
        var line = "voice asr empty decision op=\(operation) heard_speech=\(heard ? "yes" : "no")"
            + " loud_s=\(String(format: "%.2f", audio.loudSeconds)) cut_s=\(Self.unheardSpeechSeconds)"
            + " peak_dbfs=\(String(format: "%.1f", audio.peakDBFS)) chunks_sent=\(audio.chunks)"
            + " zero_chunks=\(audio.zeroChunks) since_reply_end_ms=\(sinceReply)"
            + " \(audioDiagnostics?() ?? "echo=unknown")"
        guard heard else {
            Trace.line(line + " outcome=idle")
            return
        }
        let url = ASRTurnAudio.diagnosticURL(operation: operation)
        do {
            try ASRTurnAudio.writeWAV(audio.samples, sampleRate: audio.sampleRate, to: url)
            line += " wav=\(url.path) wav_rate=\(Int(audio.sampleRate))"
        } catch {
            line += " wav=failed(\(error.localizedDescription))"
        }
        Trace.line(line + " outcome=not_caught")
        if let onUnheardSpeech { await onUnheardSpeech(operation) }
    }

    private func emitFailure(_ error: Error, push: Push) async {
        // Set before the pushes: both suspend, and a second failing chunk could slip past.
        guard !hasReportedFailure else { return }
        hasReportedFailure = true

        let reason = error.localizedDescription.isEmpty
            ? "The speech model failed."
            : error.localizedDescription
        await push(OutcomeFrame(outcome: .failed(reason)))
        await push(StateFrame(state: .listening))
    }
}
