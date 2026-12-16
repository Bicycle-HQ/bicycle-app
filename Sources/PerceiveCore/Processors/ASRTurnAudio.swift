import Foundation
import Base
import RuntimeCore

/// Measures a turn's audio for when the recogniser's final is empty.
struct ASRTurnAudio {
    var chunks = 0
    /// Seconds above `ASRProcessor.frozenPartialQuietDBFS` while no reply was playing.
    var loudSeconds: Double = 0
    var peakDBFS: Float = NearEndLevelMeter.silenceFloorDBFS
    /// Exact digital silence: the mute, or a canceller that zeroed the near end.
    var zeroChunks = 0
    /// Newest `maxSeconds` only.
    var samples: [Float] = []
    var sampleRate: Double = 16_000

    static let maxSeconds = 30.0

    mutating func observe(_ audio: CapturedAudio, replyPlaying: Bool) {
        chunks += 1
        sampleRate = audio.sampleRate
        let rms = NearEndLevelMeter.rms(of: audio.samples)
        let level = NearEndLevelMeter.decibels(rms: rms)
        peakDBFS = max(peakDBFS, level)
        if rms == 0 { zeroChunks += 1 }
        if !replyPlaying, level > ASRProcessor.frozenPartialQuietDBFS, audio.sampleRate > 0 {
            loudSeconds += Double(audio.samples.count) / audio.sampleRate
        }
        samples.append(contentsOf: audio.samples)
        let cap = Int(Self.maxSeconds * max(audio.sampleRate, 1))
        if samples.count > cap { samples.removeFirst(samples.count - cap) }
    }

    static func writeWAV(_ samples: [Float], sampleRate: Double, to url: URL) throws {
        let rate = UInt32(max(sampleRate, 1).rounded())
        var data = Data()
        func put32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func put16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); put32(36 + bytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); put32(16); put16(1); put16(1)
        put32(rate); put32(rate * 2); put16(2); put16(16)
        data.append(contentsOf: Array("data".utf8)); put32(bytes)
        for sample in samples {
            let clamped = sample.isNaN ? 0 : max(-1, min(1, sample))
            put16(UInt16(bitPattern: Int16((clamped * 32_767).rounded())))
        }
        #if !os(WASI)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        #endif
    }

    static func diagnosticURL(operation: UUID) -> URL {
        SupportDirectories.supportDirectory
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("asr-empty", isDirectory: true)
            .appendingPathComponent(operation.uuidString.lowercased() + ".wav")
    }
}
