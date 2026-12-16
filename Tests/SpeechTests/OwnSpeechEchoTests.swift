import Testing
import Foundation
@testable import Base
@testable import Perceive
@testable import Compose
@testable import TestSupport

// Canvas hearing its own reply through the speakers.

@Suite("OwnSpeechEcho")
struct OwnSpeechEchoTests {

    private static let reply = "The fact store holds what the agents learned from your commits, about four hundred kilobytes right now."

    // MARK: - Barge-in

    @Test("the reply's own words decoded over it do not interrupt it; the person's words do")
    func echoDoesNotBargeIn() async {
        let controller = InterruptionController()
        let clock = ScenarioClock()
        let recent = RecentSpeech(now: { clock.now })
        recent.record(Self.reply)
        clock.now = Date(timeIntervalSince1970: 2.0)
        recent.setPlaying(true)
        await controller.setOwnSpeech { recent.verdict(heard: $0, startedAt: $1, source: .partial) }
        let sp = await ScriptedPipeline.make([controller, EchoTTS()], names: ["controller", "tts"])
        await sp.push(EchoTTSControl.start)

        await sp.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))
        await sp.push(InterimTranscriptionFrame(text: "the fact store holds what"))
        await sp.settle()
        #expect(await sp.tail.interruptions == 0, "Canvas must not interrupt itself")

        await sp.push(InterimTranscriptionFrame(text: "hold on wait a second"))
        await sp.settle()
        #expect(await sp.tail.interruptions == 1, "the person can still talk over the reply")
    }

    @Test("two words of the reply decoded over it do not interrupt it")
    func twoWordEchoDoesNotBargeIn() async {
        let controller = InterruptionController()
        let clock = ScenarioClock()
        let recent = RecentSpeech(now: { clock.now })
        recent.record(Self.reply)
        clock.now = Date(timeIntervalSince1970: 1.0)
        recent.setPlaying(true)
        await controller.setOwnSpeech { recent.verdict(heard: $0, startedAt: $1, source: .partial) }
        let sp = await ScriptedPipeline.make([controller, EchoTTS()], names: ["controller", "tts"])
        await sp.push(EchoTTSControl.start)

        await sp.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))
        await sp.push(InterimTranscriptionFrame(text: "The"))
        await sp.push(InterimTranscriptionFrame(text: "The fact"))
        await sp.settle()
        #expect(await sp.tail.interruptions == 0, "Canvas must not interrupt itself on two echoed words")

        await sp.push(InterimTranscriptionFrame(text: "hold on"))
        await sp.settle()
        #expect(await sp.tail.interruptions == 1, "the person's two words still interrupt")
    }

    // MARK: - Turns

    @Test("an echoed final transcript does not become a turn")
    func echoedFinalIsNotATurn() async {
        let store = ConversationHistoryStore()
        let clock = ScenarioClock()
        let recent = RecentSpeech(now: { clock.now })
        recent.record(Self.reply)
        clock.now = Date(timeIntervalSince1970: 4.0)
        let aggregator = UserContextAggregator(
            store: store, ownSpeech: { recent.verdict(heard: $0, startedAt: $1, source: .final) })
        let scripted = await ScriptedPipeline.replyHistory(store, before: [aggregator])

        await scripted.push(TranscriptionFrame(text: "what the agents learned from your commits"))
        #expect(await store.messages.isEmpty)
        let types = await scripted.allTypes().flatMap { $0 }
        #expect(!types.contains("LLMRequestFrame"))

        await scripted.push(TranscriptionFrame(text: "how big is the journal"))
        #expect(await store.messages.count == 1)
    }
}

private enum EchoTTSControl: Frame { case start }

private actor EchoTTS: FrameProcessor {
    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard case EchoTTSControl.start = frame else { return .pass }
        await push(TTSStartedFrame(), .upstream)
        return .consumed
    }
}
