import AVFoundation
import Base
import Foundation
import Runtime
import Stage

enum NarratorError: LocalizedError {
    case badScript(String)
    case audio(String)

    var errorDescription: String? {
        switch self {
        case .badScript(let why): return why
        case .audio(let why): return why
        }
    }
}

/// Writes `scene-NN.wav` (48 kHz mono 16-bit), `narration.wav` with each `pause_after`, and `timings.json`.
enum SceneNarration {
    static let sampleRate: Double = 48_000

    static func run(scriptURL: URL, out: URL, route: VoiceRoute, narrator: String,
                    renderer: any NarrationRendering, voice: String) async throws -> OrderedJSON {
        let data = try Data(contentsOf: scriptURL)
        guard let script = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scenes = script["scenes"] as? [[String: Any]], !scenes.isEmpty else {
            throw NarratorError.badScript("\(scriptURL.path) has no scenes")
        }
        let files = FileManager.default
        let work = out.appendingPathComponent("work", isDirectory: true)
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: 1, interleaved: false) else {
            throw NarratorError.audio("could not make a 48 kHz mono format")
        }

        var narrations: [String] = []
        for (index, scene) in scenes.enumerated() {
            guard let narration = scene["narration"] as? String,
                  !narration.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw NarratorError.badScript("scene \(index + 1) has no narration")
            }
            try Data(narration.utf8).write(to: work.appendingPathComponent("\(stem(index)).txt"))
            narrations.append(narration)
        }
        let rendered = try await renderAll(narrations, renderer: renderer, voice: voice, work: work,
                                           limit: concurrency(route.engine))

        var timeline: [OrderedJSON] = []
        var joined: [(AVAudioPCMBuffer, Double)] = []
        var clock = 0.0
        for (index, scene) in scenes.enumerated() {
            let buffer = try resample(work.appendingPathComponent("\(stem(index)).source.wav"), to: format)
            let wav = out.appendingPathComponent("\(stem(index)).wav")
            try write([(buffer, 0)], format: format, to: wav)
            let duration = Double(buffer.frameLength) / sampleRate
            let pause = ScriptLint.pauseAfter(scene)
            let words = NarrationScript.timedWords(in: narrations[index], duration: rendered[index].duration,
                                                   wordTimings: rendered[index].wordTimings)
            timeline.append(.object([
                ("scene", .int(index + 1)),
                ("id", scene["id"].map { OrderedJSON.from($0) } ?? .string(stem(index))),
                ("audio", .string(wav.lastPathComponent)),
                ("start", .double(rounded(clock, 3))),
                ("duration", .double(rounded(duration, 3))),
                ("pause_after", .double(pause)),
                ("words", .array(words.map(json))),
            ]))
            joined.append((buffer, pause))
            clock += duration + pause
        }
        try write(joined, format: format, to: out.appendingPathComponent("narration.wav"))

        let voiceJSON = route.json(narrator: narrator)
        let total = rounded(clock, 3)
        let timings = OrderedJSON.object([("voice", voiceJSON), ("total_seconds", .double(total)),
                                          ("scenes", .array(timeline))])
        try Data(timings.printed().utf8).write(to: out.appendingPathComponent("timings.json"), options: .atomic)
        return .object([("voice", voiceJSON), ("total_seconds", .double(total)), ("scenes", .int(scenes.count))])
    }

    private static func stem(_ index: Int) -> String { String(format: "scene-%02d", index + 1) }

    /// PocketTTS shares one loaded model behind an actor, and the system voice is on-device too: one at a time.
    static func concurrency(_ engine: TTSEngineChoice) -> Int {
        switch engine {
        case .bicycle: return 4
        case .pocket, .system: return 1
        }
    }

    /// Renders up to `limit` scenes at once, writes each `scene-NN.source.wav`, and returns them in scene order.
    private static func renderAll(_ narrations: [String], renderer: any NarrationRendering, voice: String,
                                  work: URL, limit: Int) async throws -> [RenderedNarration] {
        try await withThrowingTaskGroup(of: (Int, RenderedNarration).self) { group in
            func start(_ index: Int) {
                let text = NarrationScript.spokenText(in: narrations[index])
                let source = work.appendingPathComponent("\(stem(index)).source.wav")
                group.addTask {
                    let rendered = try await renderer.render(text: text, voice: voice)
                    try rendered.audio.write(to: source, options: .atomic)
                    return (index, rendered)
                }
            }
            var next = 0
            while next < min(limit, narrations.count) { start(next); next += 1 }
            var results = [RenderedNarration?](repeating: nil, count: narrations.count)
            while let (index, rendered) = try await group.next() {
                results[index] = rendered
                FileHandle.standardError.write(Data("\(stem(index)): \(String(format: "%.2f", rendered.duration)) s\n".utf8))
                if next < narrations.count { start(next); next += 1 }
            }
            return results.map { $0! }
        }
    }

    /// The keys the narrator's word-timestamps file has always used, sorted.
    private static func json(_ word: NarrationScript.TimedWord) -> OrderedJSON {
        var pairs: [(String, OrderedJSON)] = [("end", .double(word.end)), ("is_marker", .bool(word.isMarker))]
        if let scene = word.scene { pairs.append(("scene", .string(scene))) }
        pairs += [("start", .double(word.start)), ("text", .string(word.text))]
        return .object(pairs)
    }

    static func resample(_ url: URL, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: url)
        let inputFormat = file.processingFormat
        guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw NarratorError.audio("could not read \(url.lastPathComponent)")
        }
        try file.read(into: input)
        guard let converter = AVAudioConverter(from: inputFormat, to: format) else {
            throw NarratorError.audio("cannot convert \(inputFormat) to 48 kHz mono")
        }
        converter.downmix = true
        let ratio = format.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 4096
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw NarratorError.audio("could not allocate the converted audio")
        }
        var supplied = false
        var failure: NSError?
        let status = converter.convert(to: output, error: &failure) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error {
            throw NarratorError.audio("conversion failed: \(failure?.localizedDescription ?? "unknown error")")
        }
        return output
    }

    static func write(_ parts: [(AVAudioPCMBuffer, Double)], format: AVAudioFormat, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        for (buffer, pause) in parts {
            try file.write(from: buffer)
            let frames = AVAudioFrameCount((pause * format.sampleRate).rounded())
            if frames > 0, let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) {
                silence.frameLength = frames
                if let channel = silence.floatChannelData?[0] {
                    channel.update(repeating: 0, count: Int(frames))
                }
                try file.write(from: silence)
            }
        }
    }
}
