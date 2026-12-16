import Foundation

// Every pass/fail decision lives here, so tests can reach it; `FlowCheck.swift` only taps frames.

/// Stages are tap positions, not processors: many frames are consumed by the next node and invisible at the tail.
public struct VoiceFlowLedger: Sendable {

    public enum Stage: String, Sendable, CaseIterable {
        case microphone
        case vad
        case asr
        /// The last position where `LLMRequestFrame` exists.
        case llmRequest
        case llmResponse
        /// The only position where `SpokenTextFrame` is seen: `SpeakerSink` pushes it upstream only.
        case chunker
        /// Sees the downstream copy of `TTSStartedFrame`/`TTSStoppedFrame`.
        case speaker
        case trace
    }

    public struct Sighting: Sendable, Equatable {
        /// Monotonic across the run, so ordering between stages is comparable.
        public let sequence: Int
        public let stage: Stage
        public let frame: String
        public let text: String

        public init(sequence: Int, stage: Stage, frame: String, text: String) {
            self.sequence = sequence
            self.stage = stage
            self.frame = frame
            self.text = text
        }
    }

    public private(set) var sightings: [Sighting] = []
    private var nextSequence = 0

    public init() {}

    public mutating func record(stage: Stage, frame: String, text: String = "") {
        sightings.append(Sighting(sequence: nextSequence, stage: stage, frame: frame, text: text))
        nextSequence += 1
    }

    // MARK: Queries

    public func count(_ frame: String, at stage: Stage) -> Int {
        sightings.count { $0.stage == stage && $0.frame == frame }
    }

    public func firstSequence(of frame: String, at stage: Stage) -> Int? {
        sightings.first { $0.stage == stage && $0.frame == frame }?.sequence
    }

    public func texts(of frame: String, at stage: Stage) -> [String] {
        sightings.filter { $0.stage == stage && $0.frame == frame }.map(\.text)
    }

    public func firstNonEmptyText(of frame: String, at stage: Stage) -> String? {
        sightings.first { $0.stage == stage && $0.frame == frame && !$0.text.isEmpty }?.text
    }
}

/// Ordered: `stoppedAt` is the first unmet row, to show how far the data got.
public struct VoiceFlowAudit: Sendable {

    public enum Result: Sendable, Equatable {
        case met(String)
        case unmet(String)

        public var isMet: Bool { if case .met = self { return true }; return false }

        public var detail: String {
            switch self {
            case let .met(detail), let .unmet(detail): return detail
            }
        }
    }

    public struct Row: Sendable, Equatable {
        public let stage: VoiceFlowLedger.Stage
        public let requirement: String
        public let result: Result
    }

    public let rows: [Row]
    /// Reported even when empty: empty is the finding.
    public let transcript: String

    public var passed: Bool { rows.allSatisfy { $0.result.isMet } }
    public var stoppedAt: VoiceFlowLedger.Stage? { rows.first { !$0.result.isMet }?.stage }

    /// Not 1.0: fixtures carry disfluencies no model reproduces; `asrspike` scores WER.
    public static let matchThreshold = 0.6

    public init(ledger: VoiceFlowLedger, expectedTranscript: String) {
        let heard = ledger.firstNonEmptyText(of: "TranscriptionFrame", at: .asr) ?? ""
        transcript = heard

        var rows: [Row] = []

        let audioFrames = ledger.count("AudioFrame", at: .microphone)
        rows.append(Row(
            stage: .microphone,
            requirement: "AudioFrames leave MicrophoneSource",
            result: audioFrames > 0
                ? .met("\(audioFrames) AudioFrame(s)")
                : .unmet("no AudioFrame reached the head of the chain")))

        let turnEnds = ledger.count("UserStoppedSpeakingFrame", at: .vad)
        rows.append(Row(
            stage: .vad,
            requirement: "UserStoppedSpeakingFrame fires",
            result: turnEnds > 0
                ? .met("\(turnEnds) turn end(s)")
                : .unmet("the VAD never ended a turn")))

        // Non-empty text matching the fixture, not mere arrival.
        let transcriptionFrames = ledger.count("TranscriptionFrame", at: .asr)
        let recall = VoiceFlowTranscript.recall(expected: expectedTranscript, heard: heard)
        let asrResult: Result
        if transcriptionFrames == 0 {
            asrResult = .unmet("no TranscriptionFrame at all")
        } else if heard.isEmpty {
            asrResult = .unmet(
                "\(transcriptionFrames) TranscriptionFrame(s), every one of them EMPTY")
        } else if recall < Self.matchThreshold {
            asrResult = .unmet(String(
                format: "heard \"%@\" — only %.0f%% of the fixture's words", heard, recall * 100))
        } else {
            asrResult = .met(String(format: "\"%@\" (%.0f%% of the fixture's words)", heard, recall * 100))
        }
        rows.append(Row(
            stage: .asr,
            requirement: "TranscriptionFrame with NON-EMPTY text matching the fixture",
            result: asrResult))

        let requests = ledger.count("LLMRequestFrame", at: .llmRequest)
        let deltas = ledger.count("LLMTextFrame", at: .llmResponse)
        let llmResult: Result
        if requests == 0 {
            llmResult = .unmet("no LLMRequestFrame was ever built")
        } else if deltas == 0 {
            llmResult = .unmet("\(requests) LLMRequestFrame sent, but no LLMTextFrame came back")
        } else {
            llmResult = .met("\(requests) request(s), \(deltas) LLMTextFrame delta(s)")
        }
        rows.append(Row(
            stage: .llmRequest,
            requirement: "LLMRequestFrame sent, LLMTextFrame deltas returned",
            result: llmResult))

        // Ordering, not presence: flushing only at the end would lose the streaming latency.
        let firstTTSText = ledger.firstSequence(of: "TTSTextFrame", at: .chunker)
        let responseEnd = ledger.firstSequence(of: "LLMResponseEndFrame", at: .chunker)
        let chunkerResult: Result
        switch (firstTTSText, responseEnd) {
        case (nil, _):
            chunkerResult = .unmet("no TTSTextFrame was emitted")
        case let (.some(tts), .some(end)) where tts < end:
            chunkerResult = .met("\(ledger.count("TTSTextFrame", at: .chunker)) chunk(s), first one ahead of LLMResponseEndFrame")
        case (.some, nil):
            chunkerResult = .unmet("TTSTextFrame emitted but LLMResponseEndFrame never arrived")
        default:
            chunkerResult = .unmet("every TTSTextFrame arrived AFTER LLMResponseEndFrame")
        }
        rows.append(Row(
            stage: .chunker,
            requirement: "TTSTextFrame emitted BEFORE LLMResponseEndFrame",
            result: chunkerResult))

        // Presence is checked at `.speaker`; order only at `.chunker`, where both frames cross in a fixed order.
        let startedDownstream = ledger.count("TTSStartedFrame", at: .speaker)
        let startedAtChunker = ledger.firstSequence(of: "TTSStartedFrame", at: .chunker)
        let spoken = ledger.count("SpokenTextFrame", at: .chunker)
        let firstSpoken = ledger.firstSequence(of: "SpokenTextFrame", at: .chunker)
        let speakerResult: Result
        switch (startedDownstream, startedAtChunker, firstSpoken) {
        case (0, _, _):
            speakerResult = .unmet("no TTSStartedFrame left the speaker")
        case (_, _, nil):
            speakerResult = .unmet("TTSStartedFrame fired but nothing was ever spoken")
        case let (_, .some(start), .some(first)) where start > first:
            speakerResult = .unmet("SpokenTextFrame preceded TTSStartedFrame at the same tap")
        default:
            speakerResult = .met("TTSStartedFrame, then \(spoken) SpokenTextFrame(s)")
        }
        rows.append(Row(
            stage: .speaker,
            requirement: "TTSStartedFrame, then SpokenTextFrames",
            result: speakerResult))

        // One OutcomeFrame per started turn (I3); turns are counted from `UserStoppedSpeakingFrame` at `.vad`.
        let outcomes = ledger.count("OutcomeFrame", at: .trace)
        let outcomeResult: Result
        if turnEnds == 0 {
            outcomeResult = .unmet("no turn ever ended, so no outcome could be owed")
        } else if outcomes == turnEnds {
            outcomeResult = .met("\(outcomes) OutcomeFrame(s) for \(turnEnds) turn(s)")
        } else {
            outcomeResult = .unmet(
                "\(outcomes) OutcomeFrame(s) for \(turnEnds) turn(s) — I3 violated")
        }
        rows.append(Row(
            stage: .trace,
            requirement: "one terminal OutcomeFrame per started turn",
            result: outcomeResult))

        self.rows = rows
    }
}

/// Not WER: are these the words that were spoken?
public enum VoiceFlowTranscript {

    public static func words(_ text: String) -> [String] {
        let flattened = String(text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " })
        return flattened.split(separator: " ").map(String.init)
    }

    /// Recall with multiplicity, not F1: missing words are what this guards against.
    public static func recall(expected: String, heard: String) -> Double {
        let expectedWords = words(expected)
        guard !expectedWords.isEmpty else { return heard.isEmpty ? 0 : 1 }

        var available: [String: Int] = [:]
        for word in words(heard) { available[word, default: 0] += 1 }

        var found = 0
        for word in expectedWords where (available[word] ?? 0) > 0 {
            available[word]! -= 1
            found += 1
        }
        return Double(found) / Double(expectedWords.count)
    }
}
