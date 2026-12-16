import Base
import Foundation
import Runtime
import TelemetryKit

/// Diagnostics only (`asr/recordAudio` = 1). `append` runs on the audio path: it only copies under a lock and drops when full; headers are rewritten every 5 s so a killed app leaves playable files.
final class CallAudioRecorder: MicAudioRecording, @unchecked Sendable {

    static let settingKey = "recordAudio"

    static var enabled: Bool {
        guard let raw = try? AppSettings.shared.value(.asr, settingKey) else { return false }
        return ["1", "true", "yes"].contains(raw.trimmingCharacters(in: .whitespaces).lowercased())
    }

    static var root: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".canvas-mac/logs/audio", isDirectory: true)
    }

    private static let sampleRate = 16_000
    /// About 2 minutes of all four tracks.
    private static let maxPendingBytes = 16 * 1024 * 1024
    private static let flushSeconds = 5.0

    private enum Payload {
        case floats([Float])
        case pcm(Data)
        case event(String, [(String, String)])
    }

    private struct Entry {
        let track: MicAudioTrack?
        let payload: Payload
        let wall: Date
        let bytes: Int
    }

    private struct Track {
        let handle: FileHandle
        var samples = 0
        var firstSampleLogged = false
    }

    let directory: URL
    private let queue = DispatchQueue(label: "canvas.call-audio-recorder", qos: .utility)

    // Guarded by `lock`.
    private let lock = NSLock()
    private var pending: [Entry] = []
    private var pendingBytes = 0
    private var drainScheduled = false
    private var droppedChunks = 0
    private var droppedBytes = 0
    private var closed = false

    // Touched only on `queue`.
    private var tracks: [MicAudioTrack: Track] = [:]
    private var timeline: FileHandle?
    private var timer: DispatchSourceTimer?
    private var finished = false
    private var droppedReported = 0

    init?(chainDescription: String) {
        let start = Date()
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = TimeZone(identifier: "UTC")
        stamp.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let session = TelemetryIdentity.processSessionId.uuidString.lowercased()
        directory = Self.root.appendingPathComponent("\(stamp.string(from: start))-\(session)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for track in MicAudioTrack.allCases {
                let url = directory.appendingPathComponent(track.rawValue + ".wav")
                try Self.header(dataBytes: 0).write(to: url)
                let handle = try FileHandle(forWritingTo: url)
                try handle.seekToEnd()
                tracks[track] = Track(handle: handle)
            }
            let timelineURL = directory.appendingPathComponent("timeline.jsonl")
            try Data().write(to: timelineURL)
            timeline = try FileHandle(forWritingTo: timelineURL)
        } catch {
            Trace.line("mic recording WARN could not start in \(directory.path): \(error.localizedDescription)")
            return nil
        }
        writeTimeline(kind: "start", wall: start, fields: [
            ("session_id", session), ("chain", chainDescription),
            ("sample_rate", String(Self.sampleRate)),
            ("note", "first_sample events give each file's first-sample wall time; mark events every 5 s "
                + "give samples per file at a wall time"),
        ])
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.flushSeconds, repeating: Self.flushSeconds)
        timer.setEventHandler { [weak self] in self?.flush(final: false) }
        timer.resume()
        self.timer = timer
    }

    // MARK: MicAudioRecording

    func append(_ track: MicAudioTrack, samples: [Float]) {
        enqueue(Entry(track: track, payload: .floats(samples), wall: Date(), bytes: samples.count * 2))
    }

    func append(_ track: MicAudioTrack, pcm16: Data) {
        enqueue(Entry(track: track, payload: .pcm(pcm16), wall: Date(), bytes: pcm16.count))
    }

    func event(_ kind: String, _ fields: [(String, String)]) {
        enqueue(Entry(track: nil, payload: .event(kind, fields), wall: Date(), bytes: 256))
    }

    func finish() {
        lock.lock()
        closed = true
        lock.unlock()
        queue.async { [self] in
            drain()
            flush(final: true)
        }
    }

    // MARK: Queue

    private func enqueue(_ entry: Entry) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        if pendingBytes + entry.bytes > Self.maxPendingBytes {
            droppedChunks += 1
            droppedBytes += entry.bytes
            lock.unlock()
            return
        }
        pending.append(entry)
        pendingBytes += entry.bytes
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule { queue.async { [self] in drain() } }
    }

    private func drain() {
        lock.lock()
        let batch = pending
        pending = []
        pendingBytes = 0
        drainScheduled = false
        lock.unlock()
        guard !finished else { return }
        for entry in batch {
            switch entry.payload {
            case .event(let kind, let fields):
                writeTimeline(kind: kind, wall: entry.wall, fields: fields)
            case .floats(let samples):
                write(entry.track!, data: Self.pcm16(samples), wall: entry.wall)
            case .pcm(let data):
                write(entry.track!, data: data, wall: entry.wall)
            }
        }
    }

    private func write(_ track: MicAudioTrack, data: Data, wall: Date) {
        guard var file = tracks[track], !data.isEmpty else { return }
        let count = data.count / 2
        if !file.firstSampleLogged {
            file.firstSampleLogged = true
            let first = wall.addingTimeInterval(-Double(count) / Double(Self.sampleRate))
            writeTimeline(kind: "first_sample", wall: first, fields: [
                ("file", track.rawValue + ".wav"), ("first_chunk_samples", String(count)),
                ("written_wall", Self.iso(wall)),
            ])
        }
        do {
            try file.handle.write(contentsOf: data)
            file.samples += count
            tracks[track] = file
        } catch {
            Trace.line("mic recording WARN write failed for \(track.rawValue).wav: \(error.localizedDescription); "
                + "that file stops here")
            tracks[track] = nil
        }
    }

    private func flush(final: Bool) {
        guard !finished else { return }
        var fields: [(String, String)] = []
        for track in MicAudioTrack.allCases {
            guard let file = tracks[track] else { continue }
            let bytes = UInt32(clamping: file.samples * 2)
            do {
                try file.handle.seek(toOffset: 4)
                try file.handle.write(contentsOf: Self.le32(36 &+ bytes))
                try file.handle.seek(toOffset: 40)
                try file.handle.write(contentsOf: Self.le32(bytes))
                try file.handle.seekToEnd()
            } catch {
                Trace.line("mic recording WARN header update failed for \(track.rawValue).wav")
            }
            fields.append((track.rawValue + "_samples", String(file.samples)))
        }
        lock.lock()
        let dropped = droppedChunks
        let droppedBytesNow = droppedBytes
        lock.unlock()
        fields.append(("dropped_chunks", String(dropped)))
        writeTimeline(kind: final ? "end" : "mark", wall: Date(), fields: fields)
        if dropped > droppedReported {
            Trace.line("mic recording WARN writer fell behind: dropped \(dropped) chunks "
                + "(\(droppedBytesNow) bytes) so far; the audio path was not slowed")
            droppedReported = dropped
        }
        guard final else { return }
        finished = true
        timer?.cancel()
        timer = nil
        var seconds: [String] = []
        for track in MicAudioTrack.allCases {
            guard let file = tracks[track] else { continue }
            seconds.append(String(format: "%@=%.1fs", track.rawValue, Double(file.samples) / Double(Self.sampleRate)))
            try? file.handle.close()
        }
        tracks = [:]
        try? timeline?.close()
        timeline = nil
        Trace.line("mic recording finished folder=\(directory.path) " + seconds.joined(separator: " ")
            + " dropped_chunks=\(dropped)")
    }

    private func writeTimeline(kind: String, wall: Date, fields: [(String, String)]) {
        guard let timeline else { return }
        var object: [String: Any] = [
            "kind": kind, "wall": Self.iso(wall),
            "uptime_s": String(format: "%.3f", ProcessInfo.processInfo.systemUptime),
        ]
        for (key, value) in fields { object[key] = value }
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        try? timeline.write(contentsOf: data)
    }

    // MARK: Encoding

    private static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func pcm16(_ samples: [Float]) -> Data {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for (index, sample) in samples.enumerated() {
                let clamped = sample.isNaN ? 0 : max(-1, min(1, sample))
                out[index] = Int16((clamped * 32_767).rounded()).littleEndian
            }
        }
        return data
    }

    private static func le32(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private static func le16(_ value: UInt16) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private static func header(dataBytes: UInt32) -> Data {
        var data = Data("RIFF".utf8)
        data += le32(36 &+ dataBytes)
        data += Data("WAVEfmt ".utf8)
        data += le32(16)
        data += le16(1)
        data += le16(1)
        data += le32(UInt32(sampleRate))
        data += le32(UInt32(sampleRate * 2))
        data += le16(2)
        data += le16(16)
        data += Data("data".utf8)
        data += le32(dataBytes)
        return data
    }
}
