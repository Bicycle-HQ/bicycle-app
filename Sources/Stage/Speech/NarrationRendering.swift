#if canImport(AVFoundation)
import AVFoundation
#endif
import Foundation
import Base
import RuntimeCore

// Video narration in whichever voice engine the person chose for the live agent.

public struct NarrationWordTiming: Sendable, Equatable {
    public let text: String
    public let start: TimeInterval
    public let end: TimeInterval

    public init(text: String, start: TimeInterval, end: TimeInterval) {
        self.text = text
        self.start = start
        self.end = end
    }
}

public struct RenderedNarration: Sendable {
    public let audio: Data
    public let duration: TimeInterval
    /// `nil` means the caller estimates timings from word length.
    public let wordTimings: [NarrationWordTiming]?

    public init(audio: Data, duration: TimeInterval, wordTimings: [NarrationWordTiming]?) {
        self.audio = audio
        self.duration = duration
        self.wordTimings = wordTimings
    }
}

public protocol NarrationRendering: Sendable {
    /// Written into `word-timestamps.json` so a reader can tell which engine spoke the video.
    var provider: String { get }
    func render(text: String, voice: String) async throws -> RenderedNarration
}

public struct NarrationPlan: Sendable {
    public let renderer: any NarrationRendering
    public let voice: String
}

/// Both switches are exhaustive with no `default:`, so a new `TTSEngineChoice` must handle video narration.
public enum NarrationRendererFactory {
    /// `pocket` and `system` are injected because FluidAudio and AVFoundation are linked only where those exist.
    public static func plan(
        engine: TTSEngineChoice,
        storedVoice: String,
        pocket: () -> any NarrationRendering,
        system: () -> any NarrationRendering,
        bicycleBaseURL: String = FastMode.baseURL,
        transport: any HTTPClient
    ) -> NarrationPlan {
        switch engine {
        case .system:
            // The stored id names a PocketTTS or Bicycle voice, not a system one.
            return NarrationPlan(renderer: system(), voice: "system-default")
        case .pocket:
            return NarrationPlan(renderer: pocket(), voice: PocketTTSVoice.resolve(storedVoice))
        case .bicycle:
            // Bicycle maps the Canvas id to whichever backend it reached.
            return NarrationPlan(
                renderer: BicycleNarrationRenderer(baseURL: bicycleBaseURL, transport: transport),
                voice: BicycleCloudVoice.resolve(storedVoice)
            )
        }
    }

    #if canImport(AVFoundation)
    public static func plan(
        engine: TTSEngineChoice,
        storedVoice: String,
        pocket: () -> any NarrationRendering,
        bicycleBaseURL: String = FastMode.baseURL,
        transport: any HTTPClient
    ) -> NarrationPlan {
        plan(engine: engine, storedVoice: storedVoice, pocket: pocket, system: { SystemNarrationRenderer() },
             bicycleBaseURL: bicycleBaseURL, transport: transport)
    }
    #endif

    /// Checked before a video job starts so a missing model fails at once, not at stage 3.
    public static func unavailableReason(
        engine: TTSEngineChoice, pocketModelInstalled: Bool, bicycleBaseURL: String
    ) -> String? {
        switch engine {
        case .system:
            return nil
        case .pocket:
            return pocketModelInstalled ? nil
                : "The PocketTTS voice is not downloaded yet, so Bicycle cannot narrate a video. "
                    + "Download it in Settings, or choose another voice engine."
        case .bicycle:
            return bicycleBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Bicycle Cloud has no server address, so Bicycle cannot narrate a video. "
                    + "Choose another voice engine in Settings."
                : nil
        }
    }
}

// MARK: - Bicycle

public enum BicycleNarrationError: LocalizedError, Equatable {
    case server(status: Int, message: String)
    case unreadableAudio

    public var errorDescription: String? {
        switch self {
        case let .server(status, message):
            return "Bicycle Cloud could not narrate the video (HTTP \(status)): \(message)"
        case .unreadableAudio:
            return "Bicycle Cloud returned audio Bicycle could not read."
        }
    }
}

public struct BicycleNarrationRenderer: NarrationRendering {
    public let provider = "canvas-saral"
    let baseURL: String
    let transport: any HTTPClient

    public init(baseURL: String = FastMode.baseURL,
                transport: any HTTPClient) {
        self.baseURL = baseURL
        self.transport = transport
    }

    public func render(text: String, voice: String) async throws -> RenderedNarration {
        let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: trimmedBase + "/v1/audio/speech") else {
            throw URLError(.badURL)
        }
        // A long script takes a while to synthesise in one piece.
        let request = HTTPRequest(
            url: url, method: "POST",
            headers: ["Content-Type": "application/json", "Accept": "audio/wav"],
            body: try JSONSerialization.data(withJSONObject: ["text": text, "voice": voice]),
            timeoutInterval: 300)

        let response = try await transport.send(request)
        let data = response.body
        guard (200..<300).contains(response.status) else {
            throw BicycleNarrationError.server(status: response.status, message: Self.message(in: data))
        }
        guard let duration = WAVAudio.duration(of: data) else {
            throw BicycleNarrationError.unreadableAudio
        }
        return RenderedNarration(audio: data, duration: duration, wordTimings: nil)
    }

    static func message(in body: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let detail = object["detail"] as? String, !detail.isEmpty {
            return detail
        }
        let text = String(decoding: body.prefix(500), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "no message" : text
    }
}

// MARK: - System voice

#if canImport(AVFoundation)

/// Rate matches the live system voice (`SystemUtterancePlayer`, 0.55).
public struct SystemNarrationRenderer: NarrationRendering {
    public let provider = "canvas-system"

    public init() {}

    public func render(text: String, voice: String) async throws -> RenderedNarration {
        let collector = SystemSpeechCollector()
        let (samples, sampleRate) = try await collector.synthesize(text)
        guard !samples.isEmpty, sampleRate > 0 else { throw SystemNarrationError.noAudio }
        return RenderedNarration(
            audio: WAVAudio.encode(samples: samples, sampleRate: Int(sampleRate)),
            duration: Double(samples.count) / sampleRate,
            wordTimings: nil
        )
    }
}

public enum SystemNarrationError: LocalizedError {
    case noAudio

    public var errorDescription: String? {
        "The system voice produced no audio for the video narration."
    }
}

/// `write` signals the end with an empty buffer.
private final class SystemSpeechCollector: @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()
    private let lock = NSLock()
    private var samples: [Int16] = []
    private var sampleRate: Double = 0
    private var continuation: CheckedContinuation<([Int16], Double), Error>?

    func synthesize(_ text: String) async throws -> ([Int16], Double) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = 0.55
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { self.continuation = continuation }
            synthesizer.write(utterance) { [self] buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                    finish()
                    return
                }
                append(pcm)
            }
        }
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength)
        var chunk: [Int16] = []
        if let int16 = buffer.int16ChannelData {
            chunk = Array(UnsafeBufferPointer(start: int16[0], count: count))
        } else if let float = buffer.floatChannelData {
            chunk = UnsafeBufferPointer(start: float[0], count: count).map {
                Int16(max(-1, min(1, $0)) * Float(Int16.max))
            }
        }
        lock.withLock {
            sampleRate = buffer.format.sampleRate
            samples += chunk
        }
    }

    private func finish() {
        let (continuation, result) = lock.withLock { () -> (CheckedContinuation<([Int16], Double), Error>?, ([Int16], Double)) in
            let pending = self.continuation
            self.continuation = nil
            return (pending, (samples, sampleRate))
        }
        continuation?.resume(returning: result)
    }
}
#endif

// MARK: - WAV

public enum WAVAudio {
    public static func encode(samples: [Int16], sampleRate: Int) -> Data {
        let dataSize = samples.count * 2
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + dataSize))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1)) // PCM
        append(UInt16(1)) // mono
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2)) // byte rate
        append(UInt16(2)) // block align
        append(UInt16(16)) // bits per sample
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(dataSize))
        samples.withUnsafeBytes { raw in
            for sample in raw.bindMemory(to: Int16.self) {
                append(sample)
            }
        }
        return data
    }

    /// A streamed WAV may carry a placeholder data size, so the size is capped at the bytes present.
    public static func duration(of wav: Data) -> TimeInterval? {
        let bytes = [UInt8](wav)
        guard bytes.count >= 12,
              String(decoding: bytes[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: bytes[8..<12], as: UTF8.self) == "WAVE" else { return nil }
        func uint32(at offset: Int) -> UInt32 {
            bytes[offset..<offset + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }
        var byteRate: UInt32 = 0
        var offset = 12
        while offset + 8 <= bytes.count {
            let id = String(decoding: bytes[offset..<offset + 4], as: UTF8.self)
            let size = Int(uint32(at: offset + 4))
            let body = offset + 8
            if id == "fmt ", body + 12 <= bytes.count {
                byteRate = uint32(at: body + 8)
            } else if id == "data" {
                guard byteRate > 0 else { return nil }
                let present = min(size, bytes.count - body)
                return Double(present) / Double(byteRate)
            }
            offset = body + size + (size & 1)
        }
        return nil
    }
}
