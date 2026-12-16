import Runtime
import Testing

@Suite("Debug log lines are assigned a lane")
struct DebugLineLaneTests {
    @Test("ASR lines are the voice lane")
    func asrLines() {
        #expect(DebugLineLane.classify("+1200 ms  ASR partial: how do we") == .voice)
        #expect(DebugLineLane.classify("+1400 ms  Turn ended by silence; waiting for ASR final") == .voice)
    }

    @Test("LLM lines are the model lane")
    func llmLines() {
        #expect(DebugLineLane.classify("+1500 ms  LLM response stream opened") == .model)
        #expect(DebugLineLane.classify("+1520 ms  LLM first token") == .model)
    }

    @Test("Text on its way to the speaker is the speech lane")
    func speechLines() {
        #expect(DebugLineLane.classify("+1600 ms  First text chunk handed to TTS") == .speech)
        #expect(DebugLineLane.classify("+1700 ms  PocketTTS playback started after the PCM runway") == .speech)
    }

    @Test("A transcript that mentions failure stays in its own lane")
    func transcriptIsNotAFailure() {
        #expect(DebugLineLane.classify("+900 ms  ASR final: the build failed again") == .voice)
        #expect(DebugLineLane.classify("+950 ms  LLM delta: the deploy was cancelled") == .model)
    }

    @Test("Failures and cancellations win over the subsystem they happened in")
    func failuresAndCancellations() {
        #expect(DebugLineLane.classify("+2000 ms  PocketTTS synthesis failed") == .error)
        #expect(DebugLineLane.classify("+2100 ms  lookup dispatch dropped by barge-in") == .cancelled)
    }

    @Test("Dispatch and memory lines are named")
    func dispatchAndMemory() {
        #expect(DebugLineLane.classify("+2200 ms  Confirmation requested") == .dispatch)
        #expect(DebugLineLane.classify("+2300 ms  working memory seeded for this board") == .memory)
    }

    @Test("A line naming no subsystem has no lane")
    func unclassified() {
        #expect(DebugLineLane.classify("+10 ms  Checking API credential") == nil)
    }

    @Test("A line without the elapsed stamp still classifies")
    func withoutStamp() {
        #expect(DebugLineLane.classify("ASR final: hello") == .voice)
    }
}
