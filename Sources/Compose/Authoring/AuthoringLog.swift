import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// One authoring exchange on disk: the request and every response line.
/// Logs everything for authoring; no switch, no size cap, no rotation. Scoped to authoring calls only.
struct AuthoringLog: Sendable {

    /// Named in the trace line whether or not writing worked.
    let url: URL

    private let trace: @Sendable (String) -> Void

    static var defaultDirectory: URL {
        // Through `SupportDirectories` so a scenario run's override keeps logs in its folder.
        SupportDirectories.supportDirectory
            .appendingPathComponent("authoring-logs", isDirectory: true)
    }

    /// Path separators in the job id are folded away.
    init(directory: URL, jobID: String, trace: @escaping @Sendable (String) -> Void) {
        let name = jobID
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        self.url = directory.appendingPathComponent((name.isEmpty ? "job" : name) + ".txt")
        self.trace = trace
    }

    /// Appends, so a retry lands under the first attempt. Failures are traced and swallowed: a log must never block a document.
    func append(_ section: String) {
        #if os(WASI)
        // No file system on the web host yet; the trace line still names the path.
        return
        #else
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let data = Data(section.utf8)
            if let handle = FileHandle(forWritingAtPath: url.path) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: url)
            }
        } catch {
            trace("authoring log write failed — \(error.localizedDescription) (\(url.path))")
        }
        #endif
    }

    /// Fixed plain markers (`--- response ---`) so appended attempts are searchable.
    static func section(
        job: String,
        model: String,
        attempt: Int,
        at date: Date,
        system: String,
        user: String,
        response: String,
        footer: String
    ) -> String {
        """
        === authoring job=\(job) model=\(model) attempt=\(attempt) \(timestamp(date)) ===
        --- system prompt ---
        \(system)
        --- user prompt ---
        \(user)
        --- response ---
        \(response)
        --- result ---
        \(footer)


        """
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
