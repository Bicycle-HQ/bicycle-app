import Foundation

/// `render` is `metadata + summaries` with nothing between, so the metadata half is a byte-stable cacheable prefix. Pure.
public enum FactStoreRenderer {

    /// Distinguishes "not extracted yet" from "extracted and found nothing".
    private static let pendingLine =
        "(no project summary yet; the knowledge base is still being built or could not be written)"

    /// Headers always emitted in fixed order for byte stability; `Entry.retirement` is never rendered. Ends with "\n\n".
    public static func metadata(_ doc: FactStoreDocument) -> String {
        guard doc.metadataOrigin != .pending else {
            return "# PROJECT\n\(pendingLine)\n\n"
        }

        var out = "# PROJECT\n"
        out += "Intent: \(doc.metadata.productIntent)\n\n"
        out += section(title: "## Architecture", entries: doc.metadata.architecture)
        out += section(title: "## Key decisions", entries: doc.metadata.keyDecisions)
        out += section(title: "## Invariants", entries: doc.metadata.invariants)
        out += section(title: "## Open questions", entries: doc.metadata.openQuestions)
        return out
    }

    private static func section(title: String, entries: [Entry]) -> String {
        var out = title + "\n"
        for entry in entries {
            out += "- [\(entry.id)] \(entry.text)  (source: \(entry.source))\n"
        }
        out += "\n"
        return out
    }

    /// Stored order is newest-first; not re-sorted.
    public static func summaries(_ doc: FactStoreDocument) -> String {
        var out = "# RECENT WORK\n"
        for summary in doc.summaries {
            out += "- [\(summary.at)] \(summary.kind.rawValue): \(summary.text)\n"
        }
        return out
    }

    public static func render(_ doc: FactStoreDocument) -> String {
        metadata(doc) + summaries(doc)
    }
}
