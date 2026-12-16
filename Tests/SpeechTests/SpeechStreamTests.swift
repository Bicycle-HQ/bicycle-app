import Foundation
import Testing
@testable import Base
@testable import Stage

/// A `SpeechStreaming` that replays a script.
actor ScriptedSpeechStream: SpeechStreaming {
    private var script: [SpeechStreamEvent]
    private var sink: (@Sendable (SpeechStreamEvent) -> Void)?
    private(set) var appendedSamples = 0

    init(script: [SpeechStreamEvent]) { self.script = script }

    func start(onEvent: @escaping @Sendable (SpeechStreamEvent) -> Void) async throws {
        sink = onEvent
    }
    func append(_ audio: CapturedAudio) async throws {
        appendedSamples += audio.samples.count
        guard !script.isEmpty else { return }
        sink?(script.removeFirst())
    }
    func reset() async { script.removeAll() }
}

/// What this test proves, and what it does not.
@Test("an end-of-utterance event carries the transcript with it")
func endOfUtteranceCarriesItsTranscript() async throws {
    let stream = ScriptedSpeechStream(script: [
        .partial("so the thing"),
        .partial("so the thing is"),
        .endOfUtterance("so the thing is the tests are green"),
    ])

    let seen = Collected<SpeechStreamEvent>()
    try await stream.start { event in seen.append(event) }
    for _ in 0..<3 {
        try await stream.append(CapturedAudio(samples: [Float](repeating: 0, count: 1600),
                                              sampleRate: 16_000))
    }

    #expect(seen.values.count == 3)
    #expect(seen.values.last == .endOfUtterance("so the thing is the tests are green"))
}
