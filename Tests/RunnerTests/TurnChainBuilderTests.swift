import Foundation
import Testing
import Base
import RuntimeCore
import KnowledgeBase
import Decide
import PerceiveCore
import Compose
import Stage
import AssemblyCore

/// Phase 7b: the Mac's `VoicePipelineFactory` and the shared engine build their chains with one builder
/// (`TurnChainBuilder`).
@Suite("Turn chain builder: the Mac's chain shape")
struct TurnChainBuilderTests {
    static let golden = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/mac-chain-topology.txt")

    /// The golden's sections: config name → (stage, type) lines.
    static func goldenSections() throws -> [String: [(String, String)]] {
        let text = try String(contentsOf: golden, encoding: .utf8)
        var sections: [String: [(String, String)]] = [:]
        var current: String?
        for line in text.split(separator: "\n").map(String.init) {
            if line.hasPrefix("[") { current = String(line.dropFirst().dropLast()); sections[current!] = []; continue }
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard let current, parts.count == 2 else { continue }
            sections[current, default: []].append((parts[0], parts[1]))
        }
        return sections
    }

    /// A Mac-only stage the test cannot build (the microphone, the VAD, dispatch, draw, the observers).
    actor StandIn: FrameProcessor {
        func process(_ frame: any Frame, push: Push) async -> FrameDisposition { .pass }
    }

    struct NoVoice: VoiceStreaming {
        func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    actor NoWords: StreamingTranscribing {
        func append(_ audio: CapturedAudio) async throws {}
        func volatileTranscript() async -> String { "" }
        func confirmTranscript() async throws -> String { "" }
        func reset() async {}
    }

    actor NeverAsked: ConfirmationClassifying {
        func classify(brief: String, reply: String) async throws -> ConfirmationDecision { .cancel }
    }

    /// The Mac-only stages the builder places but does not build.
    static let hostOnly: Set<String> = ["microphone", "vad", "anchor", "turnStart", "assistantResponse", "dispatch",
                                        "spokenText"]

    /// The builder, given what the factory gives it for `config`.
    static func macChain(typed: Bool, boardSide: Bool) async -> TurnChainBuilder.Built {
        let history = ConversationHistoryStore(ConversationHistory(messages: []))
        let queue = SpeechQueue(player: SilentUtterancePlayer())
        let spec = TurnChainBuilder.VoiceTurn(
            sender: NoVoice(), credential: VoiceCredential(kind: .anthropicAPIKey, token: "t"), model: "m",
            context: { VoiceContext.Assembled(prompt: "", cacheablePrefixLength: 0, hasFacts: false) },
            router: nil, presenter: nil)
        var audio: TurnChainBuilder.Audio?
        if !typed {
            audio = TurnChainBuilder.Audio(capture: [("microphone", StandIn()), ("vad", StandIn())],
                                           transcriber: NoWords(), anchor: boardSide ? StandIn() : nil)
        }
        let observes = boardSide && !typed
        return await TurnChainBuilder.build(
            typed: typed, history: history, scope: .board(id: UUID(), sessionID: "s"), ledger: nil,
            voiceTurn: spec, speech: TurnChainBuilder.Speech(queue: queue), audio: audio,
            confirmation: ConfirmationGate(classifier: NeverAsked()),
            host: TurnChainBuilder.HostStages(turnStart: boardSide ? StandIn() : nil,
                                              assistantResponse: observes ? StandIn() : nil,
                                              dispatch: StandIn(),
                                              spokenText: observes ? StandIn() : nil))
    }

    @Test("the builder gives the Mac factory's chain, stage for stage, in all four configurations",
          arguments: [("typed-bare", true, false), ("typed-app", true, true),
                      ("voice-bare", false, false), ("voice-app", false, true)])
    func macShape(config: (String, Bool, Bool)) async throws {
        let golden = try #require(try Self.goldenSections()[config.0])
        let built = await Self.macChain(typed: config.1, boardSide: config.2)
        #expect(built.names == golden.map(\.0))
        // The builder's own nodes are the factory's types; the host's are stand-ins here.
        let types = built.processors.map { String(describing: type(of: $0)) }
        for (index, (name, type)) in golden.enumerated() where !Self.hostOnly.contains(name) && index < types.count {
            #expect(types[index] == type, "\(config.0) stage \(name)")
        }
    }

    /// What `EngineVoice.voiceSession` passes (the cue stage and the final Jev call on the final words on, as
    /// the Mac's; the floor claim off).
    static func webSpeech() -> TurnChainBuilder.Speech {
        TurnChainBuilder.Speech(queue: SpeechQueue(player: SilentUtterancePlayer()))
    }

    static func webAudio() -> TurnChainBuilder.Audio {
        var audio = TurnChainBuilder.Audio(transcriber: NoWords())
        audio.claimsFloor = false
        return audio
    }

    @Test("the engine's typed chain is the Mac's typed chain without the confirmation gate and dispatch (no agents)")
    func engineTypedShape() async throws {
        let golden = try #require(try Self.goldenSections()["typed-bare"])
        let built = await TurnChainBuilder.build(
            typed: true, history: ConversationHistoryStore(ConversationHistory(messages: [])), scope: nil, ledger: nil,
            voiceTurn: TurnChainBuilder.VoiceTurn(
                sender: NoVoice(), credential: VoiceCredential(kind: .anthropicAPIKey, token: "t"), model: "m",
                context: { VoiceContext.Assembled(prompt: "", cacheablePrefixLength: 0, hasFacts: false) },
                router: nil, presenter: nil),
            speech: TurnChainBuilder.Speech(queue: SpeechQueue(player: SilentUtterancePlayer())))
        #expect(built.names == golden.map(\.0).filter { $0 != "confirmation" && $0 != "dispatch" })
    }

    @Test("the engine's spoken chain is the Mac's without the microphone, VAD, confirmation gate, dispatch and floor claim")
    func engineSpokenShape() async throws {
        let golden = try #require(try Self.goldenSections()["voice-bare"])
        let built = await TurnChainBuilder.build(
            typed: false, history: ConversationHistoryStore(ConversationHistory(messages: [])), scope: nil,
            ledger: nil,
            voiceTurn: TurnChainBuilder.VoiceTurn(
                sender: NoVoice(), credential: VoiceCredential(kind: .anthropicAPIKey, token: "t"), model: "m",
                context: { VoiceContext.Assembled(prompt: "", cacheablePrefixLength: 0, hasFacts: false) },
                router: nil, presenter: nil),
            speech: Self.webSpeech(), audio: Self.webAudio())
        let left = ["microphone", "vad", "confirmation", "dispatch", "floorClaim"]
        #expect(built.names == golden.map(\.0).filter { !left.contains($0) })
        #expect(built.interruption != nil && built.asr != nil)
    }
}
