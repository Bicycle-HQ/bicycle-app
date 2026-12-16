import Base
import Foundation
import Observation

/// Keeps the trace lines matching `prefixes`, newest last, at most `limit`, for the Debug island.
@MainActor
@Observable
final class DebugActivityLog {
    static let shared = DebugActivityLog()

    private(set) var lines: [String] = []
    static let limit = 300

    nonisolated static let prefixes = [
        "guide tour",
        "call start",
        "dispatch",
        "lookup dispatch",
        "chat replay",
        "authoring island start",
        "authoring finish",
        "authoring repair",
        "authoring timing",
        "brief sent",
        "brief send",
        "brief drafted",
    ]

    nonisolated static func keeps(_ message: String) -> Bool {
        prefixes.contains { message.hasPrefix($0) }
    }

    private var attachment: TraceAttachment?

    func start() {
        guard attachment == nil else { return }
        attachment = Trace.add(Sink())
    }

    fileprivate func append(_ line: String) {
        lines.append(line)
        if lines.count > Self.limit { lines.removeFirst(lines.count - Self.limit) }
    }

    func clear() { lines.removeAll() }

    private struct Sink: Tracer {
        var isEnabled: Bool { true }

        func write(_ line: String) {
            var message = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if message.hasPrefix("[canvas] ") { message.removeFirst("[canvas] ".count) }
            guard DebugActivityLog.keeps(message) else { return }
            let stamped = Self.stamp() + "  " + message
            Task { @MainActor in DebugActivityLog.shared.append(stamped) }
        }

        private static func stamp() -> String {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss.SSS"
            return formatter.string(from: Date())
        }
    }
}
