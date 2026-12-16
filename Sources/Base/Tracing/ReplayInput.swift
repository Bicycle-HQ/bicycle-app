import Foundation

/// One `replay input` trace line per outside input, full text, read by `scripts/replay-perception`.
public enum ReplayInput {
    public static func line(_ kind: String, _ fields: [(String, String)] = [], text: String? = nil) {
        var parts = ["replay input kind=\(kind)", String(format: "t=%.3f", Date().timeIntervalSince1970)]
        parts += fields.map { "\($0.0)=\($0.1)" }
        if let text {
            let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n")
            parts.append("text=\"\(escaped)\"")
        }
        Trace.line(parts.joined(separator: " "))
    }
}
