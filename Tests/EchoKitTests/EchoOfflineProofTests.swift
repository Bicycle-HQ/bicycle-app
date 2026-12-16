import Testing
import Foundation
import Perceive
@testable import EchoKit

/// Offline echo-cancellation proof on the `scripts/generate-aec-fixtures.py` fixture: the far end must go and the near end must stay.
/// Tagged `.slow`: loads a GGUF and processes seven seconds of audio.
extension Tag {
    @Tag static var slow: Self
}

@Suite("EchoOfflineProof", .tags(.slow))
struct EchoOfflineProofTests {

    // MARK: fixture plumbing

    struct Fixture {
        let mic: [Float]           // 16 kHz: echo + near end + room noise
        let near: [Float]          // 16 kHz: the near end alone, the ground truth
        let far24: [Float]         // 24 kHz: the reply, as PocketTTS would hand it over
        let onsetSample: Int
        let nearEndSample: Int
        let echoDelaySeconds: Double

        /// `nil` when the fixture is not generated, so a clean checkout reads as "not run here".
        static func load() -> Fixture? {
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()   // EchoKitTests
                .deletingLastPathComponent()   // Tests
                .appending(path: "Fixtures/aec")
            guard let meta = try? Data(contentsOf: root.appending(path: "fixture.json")),
                  let json = try? JSONSerialization.jsonObject(with: meta) as? [String: Any],
                  let mic = readWAV(root.appending(path: "mic.wav")),
                  let near = readWAV(root.appending(path: "near.wav")),
                  let far = readWAV(root.appending(path: "reply-far-24k.wav")),
                  let onset = json["nearEndOnsetSample"] as? Int,
                  let end = json["nearEndEndSample"] as? Int,
                  let delay = json["echoDelaySeconds"] as? Double
            else { return nil }
            return Fixture(mic: mic, near: near, far24: far,
                           onsetSample: onset, nearEndSample: end, echoDelaySeconds: delay)
        }

        /// 16-bit PCM mono, hand-rolled because this target links no media framework.
        static func readWAV(_ url: URL) -> [Float]? {
            guard let data = try? Data(contentsOf: url), data.count > 44 else { return nil }
            var cursor = 12   // past "RIFF" + size + "WAVE"
            while cursor + 8 <= data.count {
                let id = String(decoding: data[cursor..<cursor + 4], as: UTF8.self)
                let size = Int(data[cursor + 4..<cursor + 8].withUnsafeBytes {
                    $0.loadUnaligned(as: UInt32.self).littleEndian
                })
                let body = cursor + 8
                if id == "data" {
                    let end = min(body + size, data.count)
                    return stride(from: body, to: end - 1, by: 2).map { i in
                        Float(Int16(bitPattern: UInt16(data[i]) | UInt16(data[i + 1]) << 8)) / 32768
                    }
                }
                cursor = body + size + (size % 2)
            }
            return nil
        }
    }

    static func dbfs(_ samples: ArraySlice<Float>) -> Double {
        guard !samples.isEmpty else { return -120 }
        let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return 20 * log10(max((sum / Double(samples.count)).squareRoot(), 1e-12))
    }

    /// Runs the fixture through the real reference timeline and canceller in app-sized chunks, with no guessed device delay.
    static func cancel(_ f: Fixture, canceller: LocalVQEEchoCanceller) -> (out: [Float], perHopSeconds: Double) {
        let bus = EchoReferenceBus()
        let ttsFrame = 1_920
        let micChunk = 4_096
        let hopsPerChunk = micChunk / EchoReferenceAligner.hopSamples

        var out: [Float] = []
        out.reserveCapacity(f.mic.count)
        var farCursor = 0
        var elapsed: Double = 0
        var hops = 0

        for start in stride(from: 0, to: f.mic.count - micChunk + 1, by: micChunk) {
            // Keep the reference topped up ahead of this chunk, as the player would.
            let want = farCursor + Int(0.256 * 24_000) + ttsFrame
            while farCursor < min(want, f.far24.count) {
                let end = min(farCursor + ttsFrame, f.far24.count)
                bus.publishFarEnd(Array(f.far24[farCursor..<end]))
                farCursor = end
            }
            let near = Array(f.mic[start..<start + micChunk])
            guard let far = bus.takeReference(hops: hopsPerChunk) else { out += near; continue }
            let began = Date()
            out += canceller.process(near: near, far: far)
            elapsed += Date().timeIntervalSince(began)
            hops += hopsPerChunk
        }
        return (out, hops > 0 ? elapsed / Double(hops) : 0)
    }

    // MARK: the proof

    @Test("the reply is removed and the interruption survives it")
    func nearEndSurvivesDoubleTalk() throws {
        guard let fixture = Fixture.load() else {
            print("SKIP — Tests/Fixtures/aec is absent; run scripts/generate-aec-fixtures.py")
            return
        }
        guard let modelURL = LocalVQEEchoCanceller.modelURL() else {
            print("SKIP — the LocalVQE model is absent; run scripts/build-localvqe.sh")
            return
        }
        let canceller = try LocalVQEEchoCanceller(modelURL: modelURL)
        let (out, perHop) = Self.cancel(fixture, canceller: canceller)

        // Reply alone before and after the interruption, then double-talk.
        let rate = 16_000
        let farOnlyEarly = (Int(1.0 * Double(rate)))..<(Int(1.9 * Double(rate)))
        let doubleTalk = fixture.onsetSample..<fixture.nearEndSample
        let farOnlyLate = fixture.nearEndSample..<min(fixture.nearEndSample + rate, out.count)

        let micEarly = Self.dbfs(fixture.mic[farOnlyEarly])
        let outEarly = Self.dbfs(out[farOnlyEarly])
        let micDouble = Self.dbfs(fixture.mic[doubleTalk])
        let outDouble = Self.dbfs(out[doubleTalk])
        let trueNear = Self.dbfs(fixture.near[doubleTalk])
        let micLate = Self.dbfs(fixture.mic[farOnlyLate])
        let outLate = Self.dbfs(out[farOnlyLate])

        print(String(format: """

        VOI-90 offline proof — LocalVQE v1.4-AEC on Tests/Fixtures/aec
          far end only, before   mic %7.2f -> out %7.2f dBFS  (%.1f dB removed)
          DOUBLE TALK            mic %7.2f -> out %7.2f dBFS   true near end %7.2f dBFS
          far end only, after    mic %7.2f -> out %7.2f dBFS  (%.1f dB removed)
          cost                   %.3f ms per 16 ms hop  (%.1f%% of one core)

        """, micEarly, outEarly, micEarly - outEarly,
             micDouble, outDouble, trueNear,
             micLate, outLate, micLate - outLate,
             perHop * 1000, perHop / 0.016 * 100))

        // 1. The reply is removed; a misaligned reference cannot reach 20 dB.
        #expect(micEarly - outEarly > 20,
                "only \(micEarly - outEarly) dB of echo removed; suspect the alignment")

        // 2. During double-talk the near end survives, not a gated version of it.
        #expect(abs(outDouble - trueNear) < 6,
                "near end came out at \(outDouble) dBFS against a true \(trueNear) dBFS")

        // 3. Still cancelling after the interruption.
        #expect(micLate - outLate > 15,
                "the filter diverged during double-talk: only \(micLate - outLate) dB after it")

        // 4. Cost against the 16 ms hop; a tighter gate fails under parallel test load.
        #expect(perHop < 0.016, "\(perHop * 1000) ms per hop exceeds the 16 ms hop itself")
    }

    @Test("with no reply playing the canceller leaves the microphone alone")
    func noReplyIsNoOp() throws {
        // With nothing playing, the user's voice must reach the recogniser unaltered.
        guard let modelURL = LocalVQEEchoCanceller.modelURL() else { return }
        guard let fixture = Fixture.load() else { return }
        let canceller = try LocalVQEEchoCanceller(modelURL: modelURL)
        let bus = EchoReferenceBus()

        let near = Array(fixture.near[fixture.onsetSample..<fixture.onsetSample + 4_096])
        // Nothing published: the audio path skips the model.
        #expect(bus.takeReference(hops: 16) == nil)

        // Run anyway against a silent reference, it must not eat the near end.
        let silent = [Float](repeating: 0, count: near.count)
        let out = canceller.process(near: near, far: silent)
        let kept = Self.dbfs(out[...]) - Self.dbfs(near[...])
        print(String(format: "  silent reference: near end changed by %.2f dB", kept))
        #expect(abs(kept) < 3, "a silent reference cost the near end \(kept) dB")
    }
}
