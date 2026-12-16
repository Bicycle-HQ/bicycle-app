import Base
import Foundation
import RuntimeCore

/// What an island's material holds, counted by code and logged; nothing reads it yet. Items are the largest single collection, not the sum.
public struct ContentFacts: Sendable, Equatable {
    public var items: Int
    /// Deduplicated, in the order first seen.
    public var links: [String]
    public var numbersWithUnits: Int
    public var orderedSteps: Bool

    public init(items: Int = 0, links: [String] = [], numbersWithUnits: Int = 0, orderedSteps: Bool = false) {
        self.items = items
        self.links = links
        self.numbersWithUnits = numbersWithUnits
        self.orderedSteps = orderedSteps
    }

    public var traceLine: String {
        "[canvas island-plan] content facts items=\(items) links=\(links.count)"
            + " numbers_with_units=\(numbersWithUnits) ordered_steps=\(orderedSteps ? "yes" : "no")"
    }

    /// Each record is an item, and its fields are read for links.
    public static func of(_ source: AuthoringRunner.Request.Source, records: String) -> ContentFacts {
        var facts = of(source)
        guard let data = records.data(using: .utf8),
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any], !array.isEmpty else {
            return facts
        }
        facts.items = max(facts.items, array.count)
        for link in links(in: records.replacingOccurrences(of: "\\/", with: "/")) where !facts.links.contains(link) {
            facts.links.append(link)
        }
        return facts
    }

    public static func of(_ source: AuthoringRunner.Request.Source) -> ContentFacts {
        switch source {
        case let .lookup(brief: _, detail: detail, facts: facts, terms: _, units: units,
                         mode: _, promise: _, usualAnswer: _, followUps: _):
            return of(units: units, debrief: nil, detail: detail, facts: facts)
        case let .work(brief: _, debrief: debrief, units: units, detail: detail, facts: facts, terms: _,
                       mode: _, promise: _, usualAnswer: _, followUps: _):
            return of(units: units, debrief: debrief, detail: detail, facts: facts)
        case let .amend(existingDocument: _, question: _, anchorBlockID: _, material: material):
            switch material {
            case let .lookup(detail: detail, facts: facts, terms: _, units: units,
                             mode: _, promise: _, usualAnswer: _, followUps: _):
                return of(units: units, debrief: nil, detail: detail, facts: facts)
            case let .work(debrief: debrief, units: units, detail: detail, facts: facts, terms: _,
                           mode: _, promise: _, usualAnswer: _, followUps: _):
                return of(units: units, debrief: debrief, detail: detail, facts: facts)
            case let .voiceTurn(outline: outline, context: context):
                return of(outline: outline, context: context)
            }
        case let .voiceTurn(question: _, outline: outline, context: context):
            return of(outline: outline, context: context)
        case let .followUp(question: _, parentDocument: _, anchorText: anchorText):
            return of(text: anchorText ?? "", linkText: anchorText ?? "")
        }
    }

    static func of(outline: String, context: VoiceTurnContext) -> ContentFacts {
        of(text: outline, linkText: outline + "\n" + context.blocks)
    }

    static func of(units: [LookupUnit], debrief: LookupDebrief?, detail: String, facts: String) -> ContentFacts {
        var collections: [Int] = []
        var text = [detail]
        // `facts` is re-serialised JSON, whose slashes arrive escaped.
        var linkText = [detail, facts.replacingOccurrences(of: "\\/", with: "/")]
        var ordered = false

        if let rows = (try? JSONSerialization.jsonObject(with: Data(facts.utf8))) as? [Any] {
            collections.append(rows.count)
        }
        for unit in units {
            let fields = [unit.title, unit.body, unit.instance ?? ""] + unit.items + unit.rows.flatMap { $0 }
            text += fields
            linkText += fields + unit.evidence
            switch unit.kind {
            case .table: collections.append(unit.rows.count)
            case .steps: collections.append(unit.items.count); ordered = true
            case .sequence, .loop: ordered = true
            default: break
            }
        }
        if let debrief {
            collections.append(debrief.changes.count)
            collections.append(debrief.findings.count)
            let fields = [debrief.background, debrief.goal] + debrief.didDo
                + debrief.changes.map(\.why) + debrief.findings.map(\.finding)
            text += fields
            linkText += fields
        }

        var facts = of(text: text.joined(separator: "\n"), linkText: linkText.joined(separator: "\n"))
        facts.items = max(facts.items, collections.max() ?? 0)
        facts.orderedSteps = facts.orderedSteps || ordered
        return facts
    }

    static func of(text: String, linkText: String) -> ContentFacts {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        let listLines = lines.filter { $0.hasPrefix("- ") || $0.hasPrefix("* ") || $0.hasPrefix("• ") }.count
        let numberedLines = lines.filter { matches($0, numberedLine) }.count
        return ContentFacts(
            items: max(listLines, numberedLines),
            links: links(in: linkText),
            numbersWithUnits: count(numberWithUnit, in: text),
            orderedSteps: numberedLines >= 2
        )
    }

    static func links(in text: String) -> [String] {
        var seen = Set<String>()
        var found: [String] = []
        let range = NSRange(text.startIndex..., in: text)
        for match in link.matches(in: text, range: range) {
            guard let r = Range(match.range, in: text) else { continue }
            let url = String(text[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)]}'\">"))
            if seen.insert(url).inserted { found.append(url) }
        }
        return found
    }

    private static func count(_ pattern: NSRegularExpression, in text: String) -> Int {
        pattern.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func matches(_ line: String, _ pattern: NSRegularExpression) -> Bool {
        pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    // swiftlint:disable force_try
    private static let link = try! NSRegularExpression(pattern: #"https?://[^\s<>"'`]+"#)
    private static let numberedLine = try! NSRegularExpression(pattern: #"^\d{1,2}[.)]\s"#)
    /// A number with a unit after it (`12 ms`, `40%`, `3.5 GB`, `2 days`) or
    /// a currency sign before it (`$12`, `₹1,200`).
    private static let numberWithUnit = try! NSRegularExpression(
        pattern: #"(?:[$€£₹]\s?\d[\d,]*(?:\.\d+)?)|(?:\b\d[\d,]*(?:\.\d+)?\s?(?:%|(?:ms|s|sec|secs|seconds?|min|mins|minutes?|h|hrs?|hours?|days?|weeks?|months?|years?|KB|MB|GB|TB|kb|mb|gb|tb|px|pt|k|K|M|B|x|USD|INR|EUR|tokens?|users?|requests?)\b))"#
    )
    // swiftlint:enable force_try
}
