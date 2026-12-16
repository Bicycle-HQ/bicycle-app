import Foundation
import Testing
@testable import Base
@testable import Runtime

struct ModelTracePayloadTests {
    @Test func transcriptIsNotClipped() throws {
        let text = String(repeating: "A long transcript. ", count: 500)
        let payload = try #require(TraceProcessor.semanticPayload(TranscriptionFrame(text: text)) as? [String: Any])
        #expect(payload["text"] as? String == text)
    }

    @Test func capturedAudioContainsMetadataOnly() throws {
        let audio = CapturedAudio(samples: [0.25, -0.75], sampleRate: 16000)
        let payload = try #require(TraceProcessor.semanticPayload(AudioFrame(audio: audio)) as? [String: Any])
        let metadata = try #require(payload["audio"] as? [String: Any])
        let samples = try #require(metadata["samples"] as? [String: Any])
        #expect(samples["sampleCount"] as? Int == 2)
        #expect(samples["mediaPolicy"] as? String == "metadata-only")
        #expect(metadata["sampleRate"] as? Double == 16000)
        #expect(JSONSerialization.isValidJSONObject(payload))
    }

    @Test func promptMentioningTokensIsPreserved() {
        #expect(ProcessRunner.traceArguments(["-p", "Explain API tokens and password storage"]) == ["-p", "Explain API tokens and password storage"])
    }

    @Test func credentialFlagsAndConfigAreRedacted() {
        #expect(ProcessRunner.traceArguments(["exec", "--api-key", "private-value", "-c", "env.API_TOKEN=private-value", "--model", "model-x"])
            == ["exec", "--api-key", "[REDACTED]", "-c", "[REDACTED]", "--model", "model-x"])
    }
}
