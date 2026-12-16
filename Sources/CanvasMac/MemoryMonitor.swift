import Base
import Foundation
import Runtime
import Synchronization
import TelemetryKit

/// Always on: each threshold crossing logs a `memory.high` event, and from 2 GB up also runs `/usr/bin/sample` for a stack.
final class MemoryMonitor: Sendable {

    static let shared = MemoryMonitor()

    static let interval: Duration = .seconds(10)
    static let sampleFromMB = 2048
    static let sampleSeconds = 3

    /// One `sample` at a time: a second one on a swapping machine adds load and no new stack.
    private static let running = Mutex<Process?>(nil)

    static var directory: URL {
        SupportDirectories.supportDirectory
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("memory", isDirectory: true)
    }

    func start() {
        Task.detached(priority: .utility) {
            var watch = MemoryWatch()
            while !Task.isCancelled {
                if let bytes = MemoryFootprint.current(),
                   let crossing = watch.observe(footprintBytes: bytes, at: Date()) {
                    Self.report(crossing)
                }
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    private static func report(_ crossing: MemoryWatch.Crossing) {
        Telemetry.shared.record(.memoryHigh(
            thresholdMB: crossing.thresholdMB, footprintMB: crossing.footprintMB,
            growthMBPerMinute: crossing.growthMBPerMinute))
        let stamp = ISO8601DateFormatter().string(from: Date())
        let growth = crossing.growthMBPerMinute.map { "\($0) MB/min" } ?? "unknown"
        var line = "\(stamp) pid=\(getpid()) version=\(CanvasVersion.current) "
            + "footprint=\(crossing.footprintMB) MB threshold=\(crossing.thresholdMB) MB growth=\(growth)"
        if crossing.thresholdMB >= sampleFromMB, let file = captureSample(stamp: stamp, mb: crossing.thresholdMB) {
            line += " sample=\(file.lastPathComponent)"
        } else if crossing.thresholdMB >= sampleFromMB {
            line += " sample=skipped-previous-running"
        }
        append(line + "\n")
    }

    /// `sample` reads the process from outside, so it works however wedged the allocating thread is.
    private static func captureSample(stamp: String, mb: Int) -> URL? {
        guard running.withLock({ $0?.isRunning != true }) else { return nil }
        let file = directory.appendingPathComponent(
            "sample-\(mb)MB-\(stamp.replacingOccurrences(of: ":", with: "")).txt")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        process.arguments = [String(getpid()), String(sampleSeconds), "-file", file.path]
        SpawnLog.note(label: "memory-sample", binary: "/usr/bin/sample", args: [], directory: nil)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        running.withLock { $0 = process }
        return file
    }

    private static func append(_ line: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = directory.appendingPathComponent("footprint.log")
        if !fm.fileExists(atPath: log.path) { fm.createFile(atPath: log.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: log) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }
}
