import Foundation

/// Collects trace lines from whatever thread wrote them; tests assert on the wording because which thread wrote first is the diagnostic.
final class TraceLog: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [String] = []

    func accept(_ line: String) { lock.lock(); collected.append(line); lock.unlock() }

    var lines: [String] { lock.lock(); defer { lock.unlock() }; return collected }

    /// Whether any line so far carries this fragment, for closes a test must wait on.
    func contains(_ fragment: String) -> Bool {
        lines.contains { $0.contains(fragment) }
    }
}
