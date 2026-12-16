import Foundation
import Testing
@testable import Base
@testable import Stage

/// Video narration follows the voice engine the person chose for the live agent.
struct NarrationRenderingTests {

    private struct StubPocket: NarrationRendering {
        let provider = "stub-pocket"
        func render(text: String, voice: String) async throws -> RenderedNarration {
            RenderedNarration(audio: Data(), duration: 0, wordTimings: nil)
        }
    }

    private final class StubTransport: HTTPClient, @unchecked Sendable {
        let status: Int
        let body: Data
        private(set) var requests: [HTTPRequest] = []

        init(status: Int, body: Data) {
            self.status = status
            self.body = body
        }

        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            requests.append(request)
            return HTTPResponse(status: status,
                                headers: ["Content-Type": status == 200 ? "audio/wav" : "application/json"],
                                body: body)
        }
    }

    /// One second of silence: 24 kHz, mono, 16-bit.
    private static let oneSecondWAV = WAVAudio.encode(samples: [Int16](repeating: 0, count: 24_000),
                                                      sampleRate: 24_000)

    @Test("every engine the person can pick has a narration renderer and a readiness answer")
    func everyEngineNarrates() {
        var providers: Set<String> = []
        for engine in TTSEngineChoice.allCases {
            let plan = NarrationRendererFactory.plan(
                engine: engine, storedVoice: "not-a-voice",
                pocket: { StubPocket() },
                bicycleBaseURL: "https://saral.example", transport: StubTransport(status: 200, body: Data())
            )
            providers.insert(plan.renderer.provider)
            #expect(!plan.voice.isEmpty)
        }
        #expect(providers.count == TTSEngineChoice.allCases.count)

        let bicycle = NarrationRendererFactory.plan(
            engine: .bicycle, storedVoice: "garbage", pocket: { StubPocket() },
            bicycleBaseURL: "https://saral.example", transport: StubTransport(status: 200, body: Data())
        )
        #expect(bicycle.voice == BicycleCloudVoice.defaultID)
        #expect(bicycle.renderer.provider == "canvas-saral")

        #expect(NarrationRendererFactory.unavailableReason(
            engine: .pocket, pocketModelInstalled: false, bicycleBaseURL: "https://x") != nil)
        #expect(NarrationRendererFactory.unavailableReason(
            engine: .bicycle, pocketModelInstalled: false, bicycleBaseURL: "  ") != nil)
        #expect(NarrationRendererFactory.unavailableReason(
            engine: .bicycle, pocketModelInstalled: false, bicycleBaseURL: "https://x") == nil)
        #expect(NarrationRendererFactory.unavailableReason(
            engine: .system, pocketModelInstalled: false, bicycleBaseURL: "") == nil)
    }

    @Test("Bicycle narration POSTs the text and voice to /v1/audio/speech and returns the WAV")
    func bicyclePostsAndReturnsAudio() async throws {
        let transport = StubTransport(status: 200, body: Self.oneSecondWAV)
        let renderer = BicycleNarrationRenderer(baseURL: "https://saral.example", transport: transport)

        let rendered = try await renderer.render(text: "Hello there.", voice: "maya")

        let request = try #require(transport.requests.first)
        #expect(request.url.absoluteString == "https://saral.example/v1/audio/speech")
        #expect(request.method == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try #require(request.body)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: String])
        #expect(json == ["text": "Hello there.", "voice": "maya"])
        #expect(rendered.audio == Self.oneSecondWAV)
        #expect(abs(rendered.duration - 1.0) < 0.001)
        #expect(rendered.wordTimings == nil)
    }

    @Test("a Bicycle error status throws with the server's own message")
    func bicycleErrorCarriesServerMessage() async {
        let transport = StubTransport(status: 503, body: Data(#"{"detail":"TTS backend unavailable"}"#.utf8))
        let renderer = BicycleNarrationRenderer(baseURL: "https://saral.example", transport: transport)

        await #expect {
            _ = try await renderer.render(text: "Hello.", voice: "maya")
        } throws: { error in
            let message = (error as? LocalizedError)?.errorDescription ?? ""
            return message.contains("TTS backend unavailable") && message.contains("503")
        }
    }

    /// The numbers are what the pre- narrator produced for the same script: markers take no time, each word's
    /// share is its length.
    @Test("scene markers and the length-weighted timing estimate are unchanged")
    func timingEstimateUnchanged() {
        let script = "[SCENE: intro] Hi all. [SCENE:  second ]Bye"
        #expect(NarrationScript.spokenText(in: script) == "Hi all. Bye")

        let words = NarrationScript.timedWords(in: script, duration: 8)
        #expect(words.map(\.text) == ["[SCENE: intro]", "Hi", "all.", "[SCENE:  second ]", "Bye"])
        #expect(words.map(\.isMarker) == [true, false, false, true, false])
        #expect(words.map(\.scene) == ["intro", nil, nil, "second", nil])
        // Weights 2 + 4 + 3 = 9 over 8 seconds.
        let expectedStarts: [TimeInterval] = [0, 0, 16.0 / 9, 48.0 / 9, 48.0 / 9]
        let expectedEnds: [TimeInterval] = [0, 16.0 / 9, 48.0 / 9, 48.0 / 9, 8]
        for (word, (start, end)) in zip(words, zip(expectedStarts, expectedEnds)) {
            #expect(abs(word.start - start) < 1e-9)
            #expect(abs(word.end - end) < 1e-9)
        }
    }
}
