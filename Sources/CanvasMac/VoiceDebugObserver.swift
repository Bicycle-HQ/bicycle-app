import Base
import Runtime
import Foundation

/// Values come from real pipeline frames, not guessed UI transitions.
struct VoiceDebugSnapshot: Sendable {
    struct Transfer: Sendable, Identifiable {
        /// Shared with the event log's classifier so cards and log lines share colours.
        typealias Lane = DebugLineLane

        struct Field: Sendable, Identifiable {
            let name: String
            let value: String
            var id: String { name }
        }

        let id = UUID()
        let lane: Lane
        let source: String
        let destination: String
        let fields: [Field]
        let timestamp: Date
    }

    struct Metric: Sendable, Identifiable {
        let name: String
        let milliseconds: Int

        var id: String { name }
    }

    var setupEvents: [String] = []
    var eventLog: [String] = []
    var asrPartial = ""
    var asrFinal = ""
    var llmText = ""
    var ttsText = ""
    var ttsFrames = 0
    var ttsSamples = 0
    /// Played vs generated: a question nobody heard must not read as spoken.
    var ttsPlayedFrames = 0
    var metrics: [Metric] = []
    /// Zeroed at the last speech chunk, not the endpointing decision, so Smart Turn's silence cost shows.
    var timeline: [Metric] = []
    var transfers: [Transfer] = []

    /// One whole prompt in a row would push every other transfer off the screen.
    static func clip(_ value: String, limit: Int = 900) -> String {
        let normalized = value.replacingOccurrences(of: "\n", with: "\\n")
        guard normalized.count > limit else { return normalized }
        return String(normalized.prefix(limit)) + "… (+\(normalized.count - limit) chars)"
    }
}

struct VoiceModelContextReport: Sendable {
    let stableCharacters: Int
    let volatileCharacters: Int
    let memoryVersion: Int?
    let inFlightCharacters: Int
}

/// Injected at the owning taps by `VoicePipelineFactory.tap`; off, it is absent from the graph.
actor VoiceDebugObserver: FrameProcessor {
    private let report: @Sendable (VoiceDebugSnapshot) -> Void
    private let terminalTracing: Bool
    private let exhaustiveFrameTracing = ProcessInfo.processInfo.environment["CANVAS_TRACE_FRAMES"] == "1"
    private let startedAt = Date().timeIntervalSince1970
    private var turnEndedAt: TimeInterval?
    private var asrFinalAt: TimeInterval?
    private var firstTokenAt: TimeInterval?
    private var firstTTSInputAt: TimeInterval?
    private var firstPocketFrameAt: TimeInterval?
    private var firstPocketPlaybackAt: TimeInterval?
    private var lastPocketFrameAt: TimeInterval?
    private var endpointSilenceMilliseconds = 0
    private var snapshot = VoiceDebugSnapshot()

    init(report: @escaping @Sendable (VoiceDebugSnapshot) -> Void) {
        self.report = report
        terminalTracing = ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1"
    }

    func recordPreparation(_ stage: String) {
        let elapsed = milliseconds(since: startedAt)
        snapshot.setupEvents.append("+\(elapsed) ms  \(stage)")
        emit()
    }

    func recordPocketFrame(samples: Int) {
        let now = Date().timeIntervalSince1970
        if firstPocketFrameAt == nil {
            firstPocketFrameAt = now
            addMetric("First PocketTTS PCM frame", at: now)
            addTimeline("First PocketTTS PCM frame", at: now)
            log("PocketTTS generated its first 80 ms PCM frame")
        }
        if let previous = lastPocketFrameAt {
            let gapMilliseconds = Int(((now - previous) * 1_000).rounded())
            // Frames are 80 ms; over 120 ms is a lead for a perceived crackle or hesitation.
            if gapMilliseconds > 120 {
                log("PocketTTS PCM gap: \(gapMilliseconds) ms")
            }
        }
        lastPocketFrameAt = now
        snapshot.ttsFrames += 1
        snapshot.ttsSamples += samples
        emit()
    }

    func recordPocketPlayedFrame() {
        snapshot.ttsPlayedFrames += 1
        emit()
    }

    func recordPocketPlaybackStarted() {
        guard firstPocketPlaybackAt == nil else { return }
        let now = Date().timeIntervalSince1970
        firstPocketPlaybackAt = now
        addMetric("PocketTTS speaker started", at: now)
        addTimeline("PocketTTS speaker started", at: now)
        log("PocketTTS playback started after the PCM runway")
        emit()
    }

    /// A frame may cross several taps, so each signal is owned by exactly one position.
    func observe(_ frame: any Frame, at stage: String) {
        if exhaustiveFrameTracing, frameTracing,
           !(frame is SpeechStartedFrame) || stage == "chunker" {
            terminalFrame("after=\(stage) \(describe(frame))")
        }
        guard Self.owns(frame, at: stage) else { return }
        let now = Date().timeIntervalSince1970

        switch frame {
        case let end as UserStoppedSpeakingFrame:
            turnEndedAt = now
            endpointSilenceMilliseconds = Int(((end.silenceSeconds ?? 0) * 1_000).rounded())
            asrFinalAt = nil
            firstTokenAt = nil
            firstTTSInputAt = nil
            firstPocketFrameAt = nil
            firstPocketPlaybackAt = nil
            lastPocketFrameAt = nil
            snapshot.asrPartial = ""
            snapshot.asrFinal = ""
            snapshot.llmText = ""
            snapshot.ttsText = ""
            snapshot.ttsFrames = 0
            snapshot.ttsSamples = 0
            snapshot.ttsPlayedFrames = 0
            snapshot.metrics = []
            snapshot.timeline = [
                .init(name: "You stopped speaking", milliseconds: 0),
                .init(name: "Turn ended (after endpoint silence)", milliseconds: endpointSilenceMilliseconds),
            ]
            // Name the rule: "Smart Turn judged you finished" vs "the clock ran out" must be distinguishable.
            let waited = end.silenceSeconds.map { String(format: " after %.2f s of silence", $0) } ?? ""
            let rule = end.decisionReason.map { " — \($0)" } ?? ""
            log("Turn ended by \(end.reason)\(waited)\(rule); waiting for ASR final")

        case let interim as InterimTranscriptionFrame:
            guard interim.text != snapshot.asrPartial else { break }
            snapshot.asrPartial = interim.text
            log("ASR partial: \(interim.text)")

        case let final as TranscriptionFrame:
            snapshot.asrFinal = final.text
            if asrFinalAt == nil {
                asrFinalAt = now
                addMetric("ASR final", at: now)
                addTimeline("ASR final", at: now)
            }
            log("ASR final: \(final.text)")

        case is LLMResponseStartFrame:
            addTimeline("LLM request starts", at: now)
            log("LLM response stream opened")

        case let delta as LLMTextFrame:
            if firstTokenAt == nil {
                firstTokenAt = now
                addMetric("LLM first token", at: now)
                addTimeline("LLM first token", at: now)
                log("LLM first token")
            }
            snapshot.llmText = append(delta.delta, to: snapshot.llmText)
            log("LLM delta: \(delta.delta)")

        case let tts as TTSTextFrame:
            if firstTTSInputAt == nil {
                firstTTSInputAt = now
                addMetric("First TTS text chunk", at: now)
                addTimeline("First text handed to TTS", at: now)
                log("First text chunk handed to TTS")
                appendTransfer(lane: .speech, source: "voice model", destination: "Pocket TTS",
                               fields: [("text", VoiceDebugSnapshot.clip(tts.chunk.text, limit: 200))])
            }
            snapshot.ttsText = append(tts.chunk.text, to: snapshot.ttsText)
            log("TTS input: \(tts.chunk.text)")

        case is TTSStartedFrame:
            // The speaker queue became active; the system synthesizer exposes no PCM frames.
            log("TTS queue started")

        case let started as SpeechStartedFrame:
            log("Audio device began speaking: \(started.text)")

        case is TTSStoppedFrame:
            log("TTS input finished; queued audio may still be draining")

        case let outcome as OutcomeFrame:
            log("Turn outcome: \(outcome.outcome)")

        default:
            break
        }

        emit()
    }

    /// For direct test/harness use; production uses `VoiceDebugTap`.
    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        observe(frame, at: "all")
        return .pass
    }

    func recordInterruption(at stage: String, reason: InterruptionReason) {
        guard frameTracing else { return }
        terminalFrame("after=\(stage) reset reason=\(String(describing: reason))")
    }

    /// The only place the assembled context exists before it becomes an opaque request body.
    func recordModelContext(_ report: VoiceModelContextReport) {
        appendTransfer(
            lane: .model,
            source: "voice model context",
            destination: "LLM",
            fields: [
                ("transcript", snapshot.asrFinal.isEmpty ? "—" : snapshot.asrFinal),
                ("stable chars", String(report.stableCharacters)),
                ("volatile chars", String(report.volatileCharacters)),
                ("memory version", report.memoryVersion.map(String.init) ?? "none"),
                ("in-flight chars", String(report.inFlightCharacters))
            ]
        )
        emit()
    }

    func recordMemoryLoad(version: Int, characters: Int, trigger: String) {
        appendTransfer(
            lane: .memory,
            source: "memory store",
            destination: "voice model",
            fields: [
                ("version", String(version)),
                ("chars", String(characters)),
                ("trigger", trigger)
            ]
        )
        emit()
    }

    private func appendTransfer(
        lane: VoiceDebugSnapshot.Transfer.Lane,
        source: String,
        destination: String,
        fields: [(String, String)]
    ) {
        snapshot.transfers.append(.init(
            lane: lane,
            source: source,
            destination: destination,
            fields: fields.map { .init(name: $0.0, value: VoiceDebugSnapshot.clip($0.1)) },
            timestamp: Date()
        ))
        if snapshot.transfers.count > 40 {
            snapshot.transfers.removeFirst(snapshot.transfers.count - 40)
        }
    }

    fileprivate nonisolated static func owns(_ frame: any Frame, at stage: String) -> Bool {
        switch stage {
        case "asr":
            return frame is UserStoppedSpeakingFrame
                || frame is InterimTranscriptionFrame
                || frame is TranscriptionFrame
        case "cue":
            return frame is LLMResponseStartFrame || frame is LLMTextFrame
        case "chunker":
            return frame is TTSTextFrame
                || frame is TTSStartedFrame
                || frame is SpeechStartedFrame
                || frame is TTSStoppedFrame
                || frame is OutcomeFrame
        case "all":
            return true
        default:
            return false
        }
    }

    private func addMetric(_ name: String, at timestamp: TimeInterval) {
        guard let turnEndedAt else { return }
        snapshot.metrics.append(.init(
            name: name,
            milliseconds: Int(((timestamp - turnEndedAt) * 1_000).rounded())
        ))
    }

    private func addTimeline(_ name: String, at timestamp: TimeInterval) {
        guard let turnEndedAt else { return }
        snapshot.timeline.append(.init(
            name: name,
            milliseconds: endpointSilenceMilliseconds
                + Int(((timestamp - turnEndedAt) * 1_000).rounded())
        ))
    }

    private func log(_ message: String) {
        let elapsed = milliseconds(since: startedAt)
        snapshot.eventLog.append("+\(elapsed) ms  \(message)")
        if snapshot.eventLog.count > 80 {
            snapshot.eventLog.removeFirst(snapshot.eventLog.count - 80)
        }
        if terminalTracing {
            FileHandle.standardError.write(Data("[canvas voice debug] +\(elapsed) ms  \(message)\n".utf8))
        }
        Trace.forward("[canvas voice debug] +\(elapsed) ms  \(message)\n", channel: .voiceDebug)
    }

    private var frameTracing: Bool { terminalTracing || Trace.isForwarding }

    private func terminalFrame(_ message: String) {
        let elapsed = milliseconds(since: startedAt)
        let line = "[canvas frame] +\(elapsed) ms  \(message)\n"
        if terminalTracing { FileHandle.standardError.write(Data(line.utf8)) }
        Trace.forward(line, channel: .frame)
    }

    /// Records shape and timing of audio, never its samples.
    private func describe(_ frame: any Frame) -> String {
        switch frame {
        case let audio as AudioFrame:
            return String(format: "AudioFrame samples=%d rate=%.0f duration=%.0fms", audio.audio.samples.count, audio.audio.sampleRate, audio.audio.duration * 1_000)
        case let activity as VoiceActivityFrame:
            return String(format: "VoiceActivity above=%@ probability=%.3f", activity.isAboveThreshold.description, activity.probability)
        case is UserStartedSpeakingFrame:
            return "UserStartedSpeakingFrame"
        case let stopped as UserStoppedSpeakingFrame:
            let decision = stopped.decisionReason ?? "none"
            return "UserStoppedSpeakingFrame reason=\(stopped.reason) silence=\(stopped.silenceSeconds ?? 0)s decision=\(decision)"
        case let partial as InterimTranscriptionFrame:
            return "InterimTranscriptionFrame text=\(quoted(partial.text))"
        case let final as TranscriptionFrame:
            return "TranscriptionFrame text=\(quoted(final.text))"
        case let request as LLMRequestFrame:
            let last = request.messages.last?.text ?? ""
            return "LLMRequestFrame messages=\(request.messages.count) last=\(quoted(last))"
        case is LLMResponseStartFrame:
            return "LLMResponseStartFrame"
        case let text as LLMTextFrame:
            return "LLMTextFrame delta=\(quoted(text.delta))"
        case let end as LLMResponseEndFrame:
            let reason = end.stopReason ?? "none"
            return "LLMResponseEndFrame reason=\(reason)"
        case let text as TTSTextFrame:
            return "TTSTextFrame text=\(quoted(text.chunk.text)) midSentence=\(text.chunk.isMidSentence)"
        case is TTSStartedFrame:
            return "TTSStartedFrame"
        case let spoken as SpokenTextFrame:
            return "SpokenTextFrame text=\(quoted(spoken.text))"
        case let started as SpeechStartedFrame:
            return "SpeechStartedFrame text=\(quoted(started.text))"
        case is TTSStoppedFrame:
            return "TTSStoppedFrame"
        case let confirmation as ConfirmationRequestFrame:
            return "ConfirmationRequestFrame brief=\(quoted(confirmation.brief))"
        case let dispatch as DispatchRequestFrame:
            return "DispatchRequestFrame brief=\(quoted(dispatch.brief))"
        case let dispatch as DispatchFrame:
            return "DispatchFrame brief=\(quoted(dispatch.brief))"
        case let outcome as OutcomeFrame:
            return "OutcomeFrame \(String(describing: outcome.outcome))"
        case let state as StateFrame:
            return "StateFrame \(String(describing: state.state))"
        default:
            return String(describing: type(of: frame))
        }
    }

    private func quoted(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\n", with: "\\n")
        let clipped = normalized.count > 180 ? String(normalized.prefix(180)) + "…" : normalized
        return "\"\(clipped)\""
    }

    private func append(_ text: String, to current: String) -> String {
        // Separated so two chunks read as two chunks.
        let combined = current.isEmpty ? text : current + " ⏎ " + text
        // Bounded for long conversations.
        return combined.count > 8_000 ? String(combined.suffix(8_000)) : combined
    }

    private func milliseconds(since timestamp: TimeInterval) -> Int {
        Int(((Date().timeIntervalSince1970 - timestamp) * 1_000).rounded())
    }

    private func emit() {
        report(snapshot)
    }
}

/// Adding a source label to `FrameProcessor` would make every processor pay for an app-only concern.
private actor VoiceDebugTap: FrameProcessor, AudioPathReader {
    private let observer: VoiceDebugObserver
    private let stage: String
    private let exhaustiveFrameTracing = ProcessInfo.processInfo.environment["CANVAS_TRACE_FRAMES"] == "1"

    nonisolated var readsAudioFrames: Bool { exhaustiveFrameTracing }
    nonisolated var readsVoiceActivity: Bool { exhaustiveFrameTracing }

    init(observer: VoiceDebugObserver, stage: String) {
        self.observer = observer
        self.stage = stage
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard exhaustiveFrameTracing || VoiceDebugObserver.owns(frame, at: stage) else { return .pass }
        await observer.observe(frame, at: stage)
        return .pass
    }

    func interrupted(reason: InterruptionReason, push: Push) async {
        await observer.recordInterruption(at: stage, reason: reason)
    }
}

extension VoiceDebugObserver {
    nonisolated func tap(at stage: String) -> any FrameProcessor {
        VoiceDebugTap(observer: self, stage: stage)
    }
}
