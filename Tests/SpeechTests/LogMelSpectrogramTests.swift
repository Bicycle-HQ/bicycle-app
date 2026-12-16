import Foundation
import Testing

@testable import Perceive

/// The acceptance test for `LogMelSpectrogram`, and the reason it is an elementwise comparison rather than a
/// smoke test.
struct LogMelSpectrogramTests {

    /// Every element of every fixture, against the Python reference.
    @Test func matchesWhisperFeatureExtractorOnEveryFixture() throws {
        let references = try Self.referenceDirectory()
        let fixtures = try Self.fixtureDirectory()
        let blobs = try FileManager.default.contentsOfDirectory(atPath: references.path)
            .filter { $0.hasSuffix(".melref") }
            .sorted()
        #expect(blobs.count >= 17, "expected the TC1 reference set; found \(blobs.count)")

        let extractor = LogMelSpectrogram()
        var worst: (name: String, deviation: Float) = ("", 0)
        for blob in blobs {
            let stem = String(blob.dropLast(".melref".count))
            let wav = fixtures.appendingPathComponent("\(stem).wav")
            let samples = try Self.readPCM16Wav(wav)
            let expected = try Self.readReference(references.appendingPathComponent(blob))
            let actual = extractor.features(from: samples)

            #expect(actual.count == expected.count)
            var deviation = Float(0)
            for index in 0..<min(actual.count, expected.count) {
                deviation = max(deviation, abs(actual[index] - expected[index]))
            }
            if deviation > worst.deviation { worst = (stem, deviation) }
            #expect(
                deviation < 1e-3,
                "\(stem): max abs deviation \(deviation) — the extractor disagrees with WhisperFeatureExtractor by more than float32 rounding can explain")
        }
        // Printed so the number lands in the run log rather than only in a failure message; the report quotes it.
        print("LogMelSpectrogram vs WhisperFeatureExtractor — worst fixture"
            + " \(worst.name), max abs deviation \(worst.deviation)")
    }

    /// The shape the ONNX graph declares.
    @Test func producesTheShapeTheGraphDeclares() {
        let features = LogMelSpectrogram().features(from: [Float](repeating: 0, count: 4_000))
        #expect(features.count == 80 * 800)
    }

    /// Short audio must sit at the END of the window.
    @Test func shortAudioIsPaddedAtTheFront() {
        let tone = (0..<1_000).map { Float(sin(Double($0) * 0.1)) }
        let window = LogMelSpectrogram.lastWindow(of: tone)
        #expect(window.count == LogMelSpectrogram.windowSamples)
        #expect(window[0] == 0)
        #expect(window[LogMelSpectrogram.windowSamples - 1_000] == tone[0])
        #expect(window[LogMelSpectrogram.windowSamples - 1] == tone[999])
    }

    /// Longer audio keeps the TAIL, not the head — the endpoint question is about what was just said.
    @Test func longAudioKeepsTheTail() {
        let ramp = (0..<200_000).map { Float($0) }
        let window = LogMelSpectrogram.lastWindow(of: ramp)
        #expect(window.count == LogMelSpectrogram.windowSamples)
        #expect(window[0] == Float(200_000 - LogMelSpectrogram.windowSamples))
        #expect(window[LogMelSpectrogram.windowSamples - 1] == Float(199_999))
    }

    /// `np.pad(..., mode="reflect")` does not repeat the edge sample.
    @Test func reflectPaddingSkipsTheEdgeSample() {
        let padded = LogMelSpectrogram.reflectPad([1, 2, 3], by: 2)
        #expect(padded == [3, 2, 1, 2, 3, 2, 1])
    }

    /// Slaney, not HTK.
    @Test func usesTheSlaneyMelScale() {
        #expect(abs(LogMelSpectrogram.hertzToMel(0) - 0) < 1e-9)
        #expect(abs(LogMelSpectrogram.hertzToMel(200) - 3.0) < 1e-9)
        #expect(abs(LogMelSpectrogram.hertzToMel(1_000) - 15.0) < 1e-9)
        // 4000 Hz → 15 + ln(4) * 27 / ln(6.4)
        let expected = 15.0 + log(4.0) * 27.0 / log(6.4)
        #expect(abs(LogMelSpectrogram.hertzToMel(4_000) - expected) < 1e-9)
        // Round trip.
        for hertz in [0.0, 123.4, 999.9, 1_000.0, 3_210.0, 8_000.0] {
            let round = LogMelSpectrogram.melToHertz(LogMelSpectrogram.hertzToMel(hertz))
            #expect(abs(round - hertz) < 1e-6)
        }
    }

    // MARK: - Loading

    private static func repositoryRoot() throws -> URL {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
                return dir
            }
            dir = dir.deletingLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }

    private static func fixtureDirectory() throws -> URL {
        try repositoryRoot().appendingPathComponent("Tests/Fixtures/tc1")
    }

    private static func referenceDirectory() throws -> URL {
        try repositoryRoot().appendingPathComponent("Tests/Fixtures/smartturn")
    }

    /// Raw DEFLATE (what `NSData.decompressed(using: .zlib)` actually means — no zlib header, despite the
    /// name) of little-endian float32.
    private static func readReference(_ url: URL) throws -> [Float] {
        let compressed = try Data(contentsOf: url) as NSData
        let raw = try compressed.decompressed(using: .zlib) as Data
        return raw.withUnsafeBytes { buffer in
            Array(buffer.bindMemory(to: Float.self))
        }
    }

    /// Enough of a WAV reader for the fixtures: 16 kHz, mono, 16-bit PCM.
    static func readPCM16Wav(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        func u32(_ offset: Int) -> Int {
            Int(data[offset]) | Int(data[offset + 1]) << 8
                | Int(data[offset + 2]) << 16 | Int(data[offset + 3]) << 24
        }
        var offset = 12
        while offset + 8 <= data.count {
            let identifier = String(decoding: data[offset..<(offset + 4)], as: UTF8.self)
            let size = u32(offset + 4)
            if identifier == "data" {
                let end = min(data.count, offset + 8 + size)
                var samples = [Float]()
                samples.reserveCapacity((end - offset - 8) / 2)
                var cursor = offset + 8
                while cursor + 1 < end {
                    let raw = Int16(bitPattern: UInt16(data[cursor]) | UInt16(data[cursor + 1]) << 8)
                    samples.append(Float(raw) / 32_768.0)
                    cursor += 2
                }
                return samples
            }
            offset += 8 + size + (size % 2)
        }
        throw CocoaError(.fileReadCorruptFile)
    }
}
