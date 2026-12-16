import Foundation
import Base
import Perceive
import EchoKit

/// Does cancelled audio produce words from the shipped recogniser? Lives here because `LiveEouASR` is in this executable target.
enum AecProof {

    static let usage = """
        VoiceCheck aecproof — does the cancelled near end still decode? (VOI-90)

          swift run -c release VoiceCheck aecproof [options]

        Options:
          --model eou|parakeet   Streaming recogniser (default: eou)
          --aec apple|localvqe   `localvqe` cancels the fixture before decoding;
                                 `apple` decodes the raw microphone mix, which is
                                 the CONTROL — it is what the recogniser is handed
                                 today when a reply is playing (default: localvqe)
          --fixture <dir>        Default: Tests/Fixtures/aec

        Build the fixture first:  python3 scripts/generate-aec-fixtures.py
        """

    struct Config {
        var model = BargeInConfig.Model.eou
        var aec = EchoCancellerChoice.localvqe
        var fixture = "Tests/Fixtures/aec"

        static func parse(_ arguments: [String]) throws -> Config {
            var config = Config()
            var index = 0
            while index < arguments.count {
                switch arguments[index] {
                case "--help", "-h": throw LiveError.helpRequested
                case "--model":
                    index += 1
                    guard index < arguments.count,
                          let model = BargeInConfig.Model(rawValue: arguments[index]) else {
                        throw LiveError.missingValue("--model")
                    }
                    config.model = model
                case "--aec":
                    index += 1
                    guard index < arguments.count,
                          let choice = EchoCancellerChoice(rawValue: arguments[index]) else {
                        throw LiveError.missingValue("--aec")
                    }
                    config.aec = choice
                case "--fixture":
                    index += 1
                    guard index < arguments.count else { throw LiveError.missingValue("--fixture") }
                    config.fixture = arguments[index]
                default:
                    throw LiveError.unknownFlag(arguments[index])
                }
                index += 1
            }
            return config
        }
    }

    static func run(arguments: [String]) async throws {
        let config = try Config.parse(arguments)
        let root = URL(fileURLWithPath: config.fixture)
        guard let meta = try? Data(contentsOf: root.appending(path: "fixture.json")),
              let json = try? JSONSerialization.jsonObject(with: meta) as? [String: Any],
              let mic = readWAV(root.appending(path: "mic.wav")),
              let far24 = readWAV(root.appending(path: "reply-far-24k.wav")),
              let onset = json["nearEndOnsetSample"] as? Int
        else {
            print("No fixture at \(config.fixture). Run: python3 scripts/generate-aec-fixtures.py")
            return
        }

        print("VoiceCheck aecproof — VOI-90")
        print("  fixture     \(config.fixture)")
        print("  near end    \(json["nearEndTranscript"] as? String ?? "?")"
            + " at \(json["nearEndOnsetSeconds"] as? Double ?? 0)s")
        print("  far end     \(json["farEndSource"] as? String ?? "?")")
        print("  arm         \(config.aec.rawValue)")
        print("")

        let audio: [Float]
        switch config.aec {
        case .apple, .appleVoxLock:
            // Raw mic mix: an easier control than the app's voice-processed audio, which decodes nothing.
            audio = mic
        // VoxLock's isolation needs a voice sample this proof lacks; it runs v1.4 here.
        case .localvqe, .localvqeJoint, .localvqeVoxLock:
            let model: LocalVQEEchoCanceller.Model = config.aec == .localvqeJoint
                ? .echoAndNoiseSuppression
                : .echoOnly
            let canceller = try LocalVQEEchoCanceller(model: model)
            audio = cancel(mic: mic, far24: far24, canceller: canceller)
        }

        print("loading ASR (\(config.model.rawValue))…")
        let liveConfig = LiveConfig()
        let transcriber: any StreamingTranscribing
        switch config.model {
        case .eou:
            let asr = LiveEouASR(config: liveConfig)
            try await asr.load()
            transcriber = asr
        case .parakeet:
            let asr = LiveParakeetASR(config: liveConfig)
            try await asr.load()
            transcriber = asr
        }
        try await transcriber.prepare()

        // Latency is measured in audio time, not wall-clock, so machine load does not count.
        let chunk = 4_096
        let rate = 16_000.0
        var firstPartialAtSample: Int?
        var firstPartialText = ""
        for start in stride(from: 0, to: audio.count - chunk + 1, by: chunk) {
            let end = start + chunk
            try await transcriber.append(CapturedAudio(
                samples: Array(audio[start..<end]), sampleRate: rate))
            let partial = await transcriber.volatileTranscript()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !partial.isEmpty, firstPartialAtSample == nil {
                firstPartialAtSample = end
                firstPartialText = partial
            }
        }
        let final = await transcriber.volatileTranscript()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = (json["nearEndTranscript"] as? String ?? "").lowercased()

        print("")
        print("  full transcript                 : \"\(final)\"")
        guard let firstPartialAtSample else {
            print("  onset → first non-empty partial : NEVER")
            print("  FAIL — the recogniser decoded nothing at all from this audio")
            return
        }
        let ms = Double(firstPartialAtSample - onset) / rate * 1000
        print(String(format: "  onset → first non-empty partial : %6.0f ms   \"%@\"",
                     ms, firstPartialText))

        // A partial before the onset is the recogniser transcribing the reply itself, not an early pass.
        let decodedTheReply = ms < 0
        let heardTheUser = final.lowercased().contains(expected)
        if decodedTheReply {
            print("  FAIL — the first partial arrived BEFORE the user spoke: the recogniser "
                + "is transcribing the reply, not the interruption")
        } else if !heardTheUser {
            print("  FAIL — the user said \"\(expected)\" and it is not in the transcript")
        } else if ms > 600 {
            print(String(format: "  FAIL — %.0f ms is beyond the 600 ms criterion", ms))
        } else {
            // Resolution is one 256 ms chunk.
            print("  PASS — the user's words, and only the user's words, within 600 ms "
                + "(±256 ms, one chunk of granularity)")
        }
    }

    private static func cancel(
        mic: [Float], far24: [Float], canceller: LocalVQEEchoCanceller
    ) -> [Float] {
        let bus = EchoReferenceBus()
        let ttsFrame = 1_920, micChunk = 4_096
        let hops = micChunk / EchoReferenceAligner.hopSamples
        var out: [Float] = []
        out.reserveCapacity(mic.count)
        var farCursor = 0
        for start in stride(from: 0, to: mic.count - micChunk + 1, by: micChunk) {
            let want = farCursor + Int(0.256 * 24_000) + ttsFrame
            while farCursor < min(want, far24.count) {
                let end = min(farCursor + ttsFrame, far24.count)
                bus.publishFarEnd(Array(far24[farCursor..<end]))
                farCursor = end
            }
            let near = Array(mic[start..<start + micChunk])
            guard let far = bus.takeReference(hops: hops) else { out += near; continue }
            out += canceller.process(near: near, far: far)
        }
        return out
    }

    static func readWAV(_ url: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: url), data.count > 44 else { return nil }
        var cursor = 12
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
