import Foundation
import Testing
@testable import Base
@testable import Work

/// No processor, no engine, no queue lives here; these tests only pin the shapes every later task will build on.
struct FramesTests {

    // MARK: - Sendable

    /// Every frame type must be `Sendable` — the pipeline hands frames across actor boundaries
    /// (`ProcessorNode` to `ProcessorNode`) and a non-Sendable frame would not compile once Q2 exists. This
    /// function never runs; it exists so the compiler checks every type listed, in one place, rather than
    /// each conformance being an accident of some later file happening to pass a frame across an await.
    private func assertAllFramesSendable() {
        func requireSendable<T: Sendable>(_ value: T) {}

        requireSendable(StartFrame())
        requireSendable(StartInterruptionFrame(reason: .bargeIn))
        requireSendable(StopFrame())
        requireSendable(ErrorFrame(message: "x", fatal: false))
        requireSendable(AudioFrame(audio: CapturedAudio(samples: [], sampleRate: 16000)))
        requireSendable(VoiceActivityFrame(probability: 0, isAboveThreshold: false))
        requireSendable(UserStartedSpeakingFrame())
        requireSendable(UserStoppedSpeakingFrame(reason: .silence))
        requireSendable(InterimTranscriptionFrame(text: ""))
        requireSendable(TranscriptionFrame(text: ""))
        requireSendable(LLMRequestFrame(messages: []))
        requireSendable(LLMResponseStartFrame())
        requireSendable(LLMTextFrame(delta: ""))
        requireSendable(ToolCallFrame(name: "", input: [:]))
        requireSendable(LLMResponseEndFrame(stopReason: nil))
        requireSendable(TTSTextFrame(chunk: SpeechChunk(text: "", isMidSentence: false)))
        requireSendable(TTSStartedFrame())
        requireSendable(SpokenTextFrame(text: ""))
        requireSendable(TTSStoppedFrame())
        requireSendable(DispatchRequestFrame(brief: ""))
        requireSendable(ConfirmationRequestFrame(brief: ""))
        requireSendable(DispatchFrame(brief: ""))
        requireSendable(OutcomeFrame(outcome: .idle))
        requireSendable(StateFrame(state: .off))
        requireSendable(InterruptionReason.bargeIn)
        requireSendable(StopReason.silence)
        requireSendable(ConversationMessage(role: .user, text: ""))
        requireSendable(ConversationState.off)
    }

    @Test func everyFrameConformsToFrame() {
        // Compile-time proof, executed to give the runner something green: if any of these fail to satisfy
        // `Frame`, this file does not build.
        let frames: [any Frame] = [
            StartFrame(),
            StartInterruptionFrame(reason: .bargeIn),
            StopFrame(),
            ErrorFrame(message: "x", fatal: false),
            AudioFrame(audio: CapturedAudio(samples: [], sampleRate: 16000)),
            VoiceActivityFrame(probability: 0, isAboveThreshold: false),
            UserStartedSpeakingFrame(),
            UserStoppedSpeakingFrame(reason: .cap),
            InterimTranscriptionFrame(text: "hi"),
            TranscriptionFrame(text: "hi"),
            LLMRequestFrame(messages: []),
            LLMResponseStartFrame(),
            LLMTextFrame(delta: "a"),
            ToolCallFrame(name: "dispatch", input: [:]),
            LLMResponseEndFrame(stopReason: "stop"),
            TTSTextFrame(chunk: SpeechChunk(text: "hi", isMidSentence: false)),
            TTSStartedFrame(),
            SpokenTextFrame(text: "hi"),
            TTSStoppedFrame(),
            DispatchRequestFrame(brief: "b"),
            ConfirmationRequestFrame(brief: "b"),
            DispatchFrame(brief: "b"),
            OutcomeFrame(outcome: .idle),
            StateFrame(state: .listening),
        ]
        // It was the pre-roll handoff to the batch ASR pass, and that pass ceased to exist when Q5 shipped as
        // one streaming `ASRProcessor` — no processor ever pushed or matched it.
        #expect(frames.count == 24)
    }

    // MARK: - SystemFrame family

    /// `SystemFrame` conformers are exactly four.
    @Test func systemFrameConformersAreExactlyFour() {
        let systemFrames: [any SystemFrame] = [
            StartFrame(),
            StartInterruptionFrame(reason: .stopped),
            StopFrame(),
            ErrorFrame(message: "boom", fatal: true),
        ]
        #expect(systemFrames.count == 4)

        // And the converse: none of the queued/upstream frames satisfy SystemFrame.
        #expect(!(AudioFrame(audio: CapturedAudio(samples: [], sampleRate: 16000)) is any SystemFrame))
        #expect(!(TTSStartedFrame() is any SystemFrame))
        #expect(!(DispatchFrame(brief: "x") is any SystemFrame))
    }

    // MARK: - DispatchForm

    /// The form is what the person's verb asked for, and it is absent by default: a question that did not say
    /// leaves the researcher and the author on their own defaults rather than on a guess made here.
    @Test func aDispatchFrameHasNoFormOrSaidUnlessGiven() {
        #expect(DispatchFrame(brief: "b").form == nil)
        #expect(DispatchFrame(brief: "b").said == nil)
    }

    /// The raw value is the spelling the tool's enum offers on the wire, and it is hyphenated where the Swift
    /// case cannot be.
    @Test func whatIfSpellsItselfWithAHyphenOnTheWire() {
        #expect(DispatchForm(rawValue: "what-if") == .whatIf)
        #expect(DispatchForm.allCases.map(\.rawValue)
                == ["walk", "picture", "compare", "what-if", "answer"])
    }

    // MARK: - InterruptionReason

    @Test func interruptionReasonHasThreeCases() {
        let reasons: [InterruptionReason] = [.bargeIn, .stopped, .superseded]
        #expect(reasons.count == 3)
    }

    // MARK: - ConversationMessage: Equatable

    @Test func conversationMessageEquality() {
        let a = ConversationMessage(role: .user, text: "hello")
        let b = ConversationMessage(role: .user, text: "hello")
        let c = ConversationMessage(role: .assistant, text: "hello")
        #expect(a == b)
        #expect(a != c)
    }

    // MARK: - ConversationState: Equatable

    @Test func conversationStateEquality() {
        #expect(ConversationState.off == ConversationState.off)
        #expect(ConversationState.hearing("hi") == ConversationState.hearing("hi"))
        #expect(ConversationState.hearing("hi") != ConversationState.hearing("bye"))
        #expect(ConversationState.confirming(ConfirmationPrompt(brief: "x")) != ConversationState.thinking)
    }

    @Test func conversationStateHasSixCases() {
        let states: [ConversationState] = [
            .off, .listening, .hearing("x"), .thinking, .speaking, .confirming(ConfirmationPrompt(brief: "x")),
        ]
        #expect(states.count == 6)
    }

    // MARK: - LookupVerb: two agents, and the ledger written before them

    @Test func thereAreTwoVerbsOneForEachAgent() {
        // 7ae52890 and later added Cursor, OpenCode and Pi; Claude and Codex lead.
        #expect(HarnessRegistry.current.ids == [.claude, .codex, .cursor, .opencode, .pi])
        #expect(HarnessRegistry.current.defaultID == .claude)
    }

    /// The ledger on disk already holds `lookupStarted` rows written under the five-verb vocabulary.
    @Test("the legacy raw values decode as the background agent they always were",
          arguments: ["code", "web", "mcp"])
    func legacyVerbsDecode(raw: String) throws {
        let decoded = try JSONDecoder().decode(LookupVerb.self, from: Data("\"\(raw)\"".utf8))
        #expect(decoded == .claude)
    }

    @Test("today's raw values round-trip", arguments: [LookupVerb.claude, .codex])
    func verbsRoundTrip(verb: LookupVerb) throws {
        let data = try JSONEncoder().encode(verb)
        #expect(String(decoding: data, as: UTF8.self) == "\"\(verb.rawValue)\"")
        #expect(try JSONDecoder().decode(LookupVerb.self, from: data) == verb)
    }

    /// The closed enum refused an unknown verb; the harness identity is open, because a board saved with a
    /// harness this build does not register must still load.
    @Test("an unknown verb decodes as itself, never as a silent .claude")
    func unknownVerbDecodesAsItself() throws {
        let decoded = try JSONDecoder().decode(LookupVerb.self, from: Data("\"telepathy\"".utf8))
        #expect(decoded.rawValue == "telepathy")
        #expect(decoded != .claude)
        #expect(HarnessRegistry.current.adapter(for: decoded) == nil)
    }

    @Test("an empty verb is a decoding failure")
    func emptyVerbFails() {
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(LookupVerb.self, from: Data("\"\"".utf8))
        }
    }

    /// Journal rows written, as the journal holds them: the verb is a bare string inside a keyed object.
    @Test("a legacy verb inside a persisted row decodes, and re-encodes as the current value",
          arguments: [("code", "claude"), ("web", "claude"), ("mcp", "claude"),
                      ("claude", "claude"), ("codex", "codex")])
    func legacyVerbInsideARow(raw: String, current: String) throws {
        struct Row: Codable { let verb: LookupVerb }
        let row = try JSONDecoder().decode(Row.self, from: Data(#"{"verb":"\#(raw)"}"#.utf8))
        #expect(row.verb.rawValue == current)
        #expect(String(decoding: try JSONEncoder().encode(row), as: UTF8.self) == #"{"verb":"\#(current)"}"#)
    }
}
