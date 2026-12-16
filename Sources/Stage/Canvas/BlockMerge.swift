import Foundation

// Typing during a rewrite of the same block is allowed; typed text is appended after the rewrite,
// never lost.

public enum BlockMerge {
    /// The rewrite, then every run of words inserted between `base` and `current`, in order.
    public static func landing(rewrite: String, base: String, current: String) -> String {
        let before = words(base)
        let after = words(current)
        let diff = after.difference(from: before)
        var offsets: [Int] = []
        for change in diff {
            if case let .insert(offset, _, _) = change { offsets.append(offset) }
        }
        offsets.sort()
        var runs: [String] = []
        var run: [String] = []
        var last: Int?
        for offset in offsets {
            if let last, offset != last + 1, !run.isEmpty {
                runs.append(run.joined(separator: " "))
                run = []
            }
            run.append(after[offset])
            last = offset
        }
        if !run.isEmpty { runs.append(run.joined(separator: " ")) }
        return ([rewrite] + runs).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }
}
