import Base
import Runtime
import KnowledgeBase
import Foundation

/// Why `claude -p` exited non-zero. Budget caps and refusals exit 1 with an empty stderr
/// and put the reason in the stdout result envelope, so stderr alone is not enough.
public enum ClaudeCLIFailure {

    public struct Description: Sendable, Equatable {
        public var reason: String
        public var subtype: String?

        public init(reason: String, subtype: String?) {
            self.reason = reason
            self.subtype = subtype
        }
    }

    /// Order: stderr, then the envelope's `subtype` and `errors` (or `result`), then a stdout snippet, then "no output".
    public static func describe(stdout: Data, stderr: Data, status: Int32) -> Description {
        let stderrText = String(decoding: stderr.prefix(1024), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !stderrText.isEmpty {
            return Description(reason: stderrText, subtype: nil)
        }

        if let envelope = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any] {
            let subtype = (envelope["subtype"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var detail = ""
            if let errors = envelope["errors"] as? [Any] {
                detail = errors.compactMap { $0 as? String }.joined(separator: "; ")
            }
            if detail.isEmpty, let result = envelope["result"] as? String {
                detail = result.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let parts = [subtype, detail.isEmpty ? nil : detail].compactMap { $0 }.filter { !$0.isEmpty }
            if !parts.isEmpty {
                return Description(reason: parts.joined(separator: " — "), subtype: subtype)
            }
        }

        let snippet = String(decoding: stdout.prefix(300), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !snippet.isEmpty {
            return Description(reason: snippet, subtype: nil)
        }
        return Description(reason: "no output", subtype: nil)
    }

    public static func reason(stdout: Data, stderr: Data, status: Int32) -> String {
        describe(stdout: stdout, stderr: stderr, status: status).reason
    }

    /// Longer than the person's 300-character snippet: envelope fields often sit past byte 300.
    public static func traceSnippet(_ stdout: Data) -> String {
        String(decoding: stdout.prefix(600), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ")
    }
}
