import AVFoundation
import Foundation
import Stage

/// Files are 16 kHz mono 16-bit PCM with equal samples per chunk, so they line up sample for sample. The tap callback only copies; writes happen on `queue`.
final class MicrophoneRecorder: @unchecked Sendable {

    struct Plan: Sendable {
        enum Mode: String, Sendable {
            case apple
            case aecOnly = "aec-only"
            case aecNoise = "aec-noise"
            case aecVoxLock = "aec-voxlock"
        }

        let mode: Mode
        let modelFile: String?
        let noiseGateDBFS: Float?
    }

    static let sampleRate = 16_000

    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".canvas-mac/audio-recordings", isDirectory: true)
    }

    private struct Track {
        let handle: FileHandle
        var samples = 0
    }

    private let queue = DispatchQueue(label: "canvas.microphone-recorder", qos: .utility)
    private let directory: URL
    private let plan: Plan
    // Touched only on `queue`.
    private var mic: Track?
    private var reference: Track?
    private var processed: Track?
    private var isolated: Track?
    private var finished = false

    init?(plan: Plan, inputDeviceName: String?) {
        self.plan = plan
        let start = Date()
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd-HHmmss"
        directory = Self.folder.appendingPathComponent(
            "\(stamp.string(from: start))-\(plan.mode.rawValue)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if plan.mode == .apple {
                mic = try Self.openTrack(directory.appendingPathComponent("mic-apple-processed.wav"))
            } else {
                mic = try Self.openTrack(directory.appendingPathComponent("mic-raw.wav"))
                reference = try Self.openTrack(directory.appendingPathComponent("reference.wav"))
                processed = try Self.openTrack(directory.appendingPathComponent("processed.wav"))
                if plan.mode == .aecVoxLock {
                    isolated = try Self.openTrack(directory.appendingPathComponent("isolated.wav"))
                }
            }
            var info = "mode: \(plan.mode.rawValue)\n"
            info += "model file: \(plan.modelFile ?? "none (macOS voice processing)")\n"
            info += "noise gate: " + (plan.noiseGateDBFS.map { "\($0) dBFS" } ?? "none") + "\n"
            info += "start time: \(ISO8601DateFormatter().string(from: start))\n"
            info += "input device: \(inputDeviceName ?? "unknown")\n"
            info += "sample rate: \(Self.sampleRate) Hz, mono, 16-bit PCM\n"
            if plan.mode == .aecVoxLock {
                info += "isolated.wav: processed.wav after voice isolation, which delays it by "
                    + "384 samples (24 ms)\n"
            }
            try Data(info.utf8).write(to: directory.appendingPathComponent("info.txt"))
        } catch {
            FileHandle.standardError.write(Data(
                "[canvas recording] could not start a microphone recording in \(directory.path): \(error)\n".utf8))
            Telemetry.shared.error(.storage, "mic_recording_start_failed")
            return nil
        }
        FileHandle.standardError.write(Data(
            "[canvas recording] microphone recording saved to \(directory.path) (0 s)\n".utf8))
    }

    /// A missing or short reference is written as silence so the files stay the same length.
    func append(mic samples: [Float], reference far: [Float]?, processed out: [Float]?, isolated iso: [Float]? = nil) {
        queue.async { [self] in
            guard !finished else { return }
            let count = samples.count
            Self.write(samples, to: &mic)
            if reference != nil {
                var padded = far ?? []
                if padded.count < count { padded += [Float](repeating: 0, count: count - padded.count) }
                Self.write(Array(padded.prefix(count)), to: &reference)
            }
            if processed != nil {
                var cleaned = out ?? samples
                if cleaned.count < count { cleaned += [Float](repeating: 0, count: count - cleaned.count) }
                Self.write(Array(cleaned.prefix(count)), to: &processed)
            }
            if isolated != nil {
                var voice = iso ?? out ?? samples
                if voice.count < count { voice += [Float](repeating: 0, count: count - voice.count) }
                Self.write(Array(voice.prefix(count)), to: &isolated)
            }
        }
    }

    func finish() {
        queue.async { [self] in
            guard !finished else { return }
            finished = true
            let seconds = Double(mic?.samples ?? 0) / Double(Self.sampleRate)
            for track in [mic, reference, processed, isolated].compactMap({ $0 }) {
                Self.close(track)
            }
            mic = nil; reference = nil; processed = nil; isolated = nil
            FileHandle.standardError.write(Data(
                ("[canvas recording] microphone recording saved to \(directory.path) ("
                 + String(format: "%.1f", seconds) + " s)\n").utf8))
        }
    }

    private static func openTrack(_ url: URL) throws -> Track {
        // An empty WAV is exactly the 44-byte header with zero sizes.
        let header = WAVAudio.encode(samples: [], sampleRate: sampleRate)
        try header.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        return Track(handle: handle)
    }

    private static func write(_ samples: [Float], to track: inout Track?) {
        guard track != nil else { return }
        var bytes = Data(capacity: samples.count * 2)
        for sample in samples {
            let clipped = max(-1, min(1, sample))
            let value = Int16(clipped * Float(Int16.max)).littleEndian
            withUnsafeBytes(of: value) { bytes.append(contentsOf: $0) }
        }
        do {
            try track!.handle.write(contentsOf: bytes)
            track!.samples += samples.count
        } catch {
            // Stop writing this file rather than retrying on every chunk.
            FileHandle.standardError.write(Data("[canvas recording] write failed: \(error)\n".utf8))
            Telemetry.shared.error(.storage, "mic_recording_write_failed")
            track = nil
        }
    }

    private static func close(_ track: Track) {
        let dataSize = UInt32(clamping: track.samples * 2)
        func field(_ value: UInt32) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        try? track.handle.seek(toOffset: 4)
        try? track.handle.write(contentsOf: field(36 &+ dataSize))
        try? track.handle.seek(toOffset: 40)
        try? track.handle.write(contentsOf: field(dataSize))
        try? track.handle.close()
    }
}
