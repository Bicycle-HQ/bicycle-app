import Base
import Foundation
import Runtime

/// A Codex run does not start when its volume has less than `minimumFreeBytes` free.
public enum AgentDiskCheck {

    /// 2 GB.
    public static let minimumFreeBytes: Int64 = 2_000_000_000

    /// A path that does not exist yet is measured at its nearest existing parent.
    public static func freeBytes(atPath path: String) -> Int64? {
        var url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" {
            url = url.deletingLastPathComponent()
        }
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
              let free = values.volumeAvailableCapacity else { return nil }
        return Int64(free)
    }

    /// When free space cannot be read the run starts and the trace says so.
    public static func blocking(cwd: String, runID: UUID) -> LookupFailure? {
        let run = runID.uuidString.lowercased()
        guard let free = freeBytes(atPath: cwd) else {
            Trace.line("agent run disk check unavailable run=\(run) cwd=\(cwd)")
            return nil
        }
        guard free < minimumFreeBytes else { return nil }
        let freeGB = Double(free) / 1_000_000_000
        Trace.line("agent run blocked reason=low_disk free_gb=\(String(format: "%.2f", freeGB))"
                   + " min_gb=\(minimumFreeBytes / 1_000_000_000) run=\(run) cwd=\(cwd)")
        return .lowDisk(freeBytes: free, minimumBytes: minimumFreeBytes)
    }
}
