import Foundation
import Base

/// Also writes ~/Library/Logs/Bicycle/wispr.log: a run opened from Finder has no stderr.
enum WisprLog {
    private static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Bicycle", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("wispr.log")
    }()

    static func line(_ message: String) {
        let text = "wispr: " + message
        Trace.line(text)
        let stamped = ISO8601DateFormatter().string(from: Date()) + " " + text + "\n"
        guard let data = stamped.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}
