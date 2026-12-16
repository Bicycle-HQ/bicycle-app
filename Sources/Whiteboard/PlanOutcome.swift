import Base
import Foundation

/// Writes each step's outcome from the hacker's report onto the drawn plan, as ops the caller sends
/// through the normal draw path.
public enum PlanOutcome {

    /// A run without a sealed plan must not annotate whatever is on the whiteboard when it returns.
    public static func cameFromADrawnPlan(brief: String) -> Bool {
        brief.contains(DrawnPlan.heading)
    }

    /// Matches by id, else by label substring, case-insensitive. A node no line names gets nothing,
    /// so the plan never claims work nobody did.
    public static func annotations(plan: DrawnPlan, debrief: LookupDebrief) -> [DrawOperation] {
        plan.nodes.compactMap { node in
            let did = debrief.didDo.first { names(node, in: $0) }
            let files = debrief.changes
                .filter { names(node, in: $0.file) || names(node, in: $0.why) }
                .map { URL(fileURLWithPath: $0.file).lastPathComponent }
            guard did != nil || !files.isEmpty else { return nil }

            var parts: [String] = []
            if let did { parts.append(shortened(did)) }
            if !files.isEmpty { parts.append(files.joined(separator: ", ")) }
            parts.append(debrief.verified.contains { names(node, in: $0) } ? "verified" : "not verified")
            return DrawOperation(op: DrawOperation.annotate, id: node.id,
                                 text: parts.joined(separator: " — "))
        }
    }

    private static func names(_ node: DrawnPlan.Node, in line: String) -> Bool {
        let haystack = line.lowercased()
        if haystack.contains(node.id.lowercased()) { return true }
        let label = node.label.lowercased()
        return !label.isEmpty && haystack.contains(label)
    }

    /// Cut on a word boundary with an ellipsis; a note is read at a glance.
    static let lineLimit = 90

    static func shortened(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > lineLimit else { return trimmed }
        let head = trimmed.prefix(lineLimit)
        guard let cut = head.lastIndex(of: " ") else { return String(head) + "…" }
        return String(head[head.startIndex..<cut]) + "…"
    }
}
