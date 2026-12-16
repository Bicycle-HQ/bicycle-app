import Foundation
import Testing
@testable import Runtime

struct ModelTraceTests {
    @Test func retainsCompleteModelTextButRedactsCredentials() throws {
        let prompt = String(repeating: "full prompt ", count: 1_000)
        let result = try #require(ModelTrace.sanitized([
            "prompt": prompt, "api_key": "private", "authorization": "Bearer private",
            "usage": ["input_tokens": 42],
        ]) as? [String: Any])
        #expect(result["prompt"] as? String == prompt)
        #expect(result["api_key"] as? String == "[REDACTED]")
        #expect(result["authorization"] as? String == "[REDACTED]")
        #expect((result["usage"] as? [String: Any])?["input_tokens"] as? Int == 42)
    }

    @Test func omitsEmbeddedMediaAndSignedURLCredentials() throws {
        let result = try #require(ModelTrace.sanitized([
            "source": ["type": "base64", "media_type": "image/png", "data": "raw-media"],
            "audio": ["data": "raw-audio", "format": "wav"],
            "image_url": "https://user:password@example.com/image.png?token=secret#private",
            "text": "image data:image/png;base64,AAAA",
        ]) as? [String: Any])
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
        #expect(!encoded.contains("raw-media"))
        #expect(!encoded.contains("raw-audio"))
        #expect(!encoded.contains("AAAA"))
        #expect(result["image_url"] as? String == "https://example.com/image.png")
    }

    @Test func redactsSecretsInCLIAssignmentsAndJSONLines() throws {
        let value = ModelTrace.sanitized("TYPESAFE_API_KEY=private-value") as? String
        #expect(value == "TYPESAFE_API_KEY=[REDACTED]")
        let json = try #require(ModelTrace.sanitized(#"{"access_token":"private","output":"keep all this"}"#) as? String)
        #expect(!json.contains("private"))
        #expect(json.contains("keep all this"))
    }

    @Test func plainTextAuthorizationCannotLeaveBearerTokenBehind() {
        for text in ["Authorization: Bearer abcdefghijklmnop", "token=abcdefghijklmnop", "secret=abcdefghijklmnop", "apiKey=abcdefghijklmnop"] {
            let output = ModelTrace.sanitized(text) as? String ?? ""
            #expect(!output.contains("abcdefghijklmnop"))
        }
    }

    @Test func audioDeltasAreMetadataWhileTextDeltasSurvive() throws {
        let image = try #require(ModelTrace.sanitized(["type": "image_generation_call", "result": "base64-image"]) as? [String: Any])
        #expect(image["result"] as? String == nil)
        let audio = try #require(ModelTrace.sanitized(["type": "response.audio.delta", "delta": "base64-audio"]) as? [String: Any])
        let text = try #require(ModelTrace.sanitized(["type": "response.output_text.delta", "delta": "hello"]) as? [String: Any])
        #expect(audio["delta"] as? String == nil)
        #expect(text["delta"] as? String == "hello")
    }
}
