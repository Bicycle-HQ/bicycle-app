import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// For the `authoring overlap` log line only; nothing reads it to decide anything.
public struct AuthoringOverlap: Equatable, Sendable {
    public let same: Int
    public let parentTotal: Int
    public let new: Int
    public let changed: Int

    /// At least 80% of the parent's statements came back unchanged.
    public var nearCopy: Bool {
        parentTotal > 0 && Double(same) / Double(parentTotal) >= 0.8
    }

    public static func count(parent: String, authored: String) -> AuthoringOverlap {
        let before = statements(in: parent)
        let after = statements(in: authored)
        var same = 0
        var changed = 0
        for (id, text) in before {
            guard let other = after[id] else { continue }
            if other == text { same += 1 } else { changed += 1 }
        }
        let new = after.keys.filter { before[$0] == nil }.count
        return AuthoringOverlap(same: same, parentTotal: before.count, new: new, changed: changed)
    }

    /// A repeated identifier keeps its last line.
    private static func statements(in document: String) -> [String: String] {
        var result: [String: String] = [:]
        for raw in document.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw)
            guard let id = OpenUILang.statementID(of: line) else { continue }
            result[id] = line.trimmingCharacters(in: .whitespaces)
        }
        return result
    }
}

extension AuthoringRunner.Request.Source {
    var traceKind: String {
        switch self {
        case .lookup: "lookup"
        case .work: "work"
        case .followUp: "follow_up_click"
        case .amend(existingDocument: _, question: _, anchorBlockID: _, material: .voiceTurn): "amend_voice_turn"
        case .amend: "amend"
        case .voiceTurn: "voice_turn"
        }
    }

    /// Units and debriefs are measured by their printed form, an estimate, not the prompt's exact bytes.
    var traceSizes: (questionChars: Int, parentBytes: Int, newMaterialBytes: Int) {
        switch self {
        case let .lookup(brief, detail, facts, terms, units, _, promise, usualAnswer, followUps):
            return (brief.count, 0, Self.bytes(detail, facts, promise, usualAnswer)
                + Self.bytes(terms) + Self.bytes(units) + Self.bytes(followUps))
        case let .work(brief, debrief, units, detail, facts, terms, _, promise, usualAnswer, followUps):
            return (brief.count, 0, Self.bytes(detail, facts, promise, usualAnswer)
                + Self.bytes(terms) + Self.bytes(units) + Self.bytes(followUps)
                + String(describing: debrief).utf8.count)
        case let .followUp(question, parentDocument, _):
            return (question.count, parentDocument.utf8.count, 0)
        case let .amend(existingDocument, question, _, material):
            return (question.count, existingDocument.utf8.count, Self.bytes(material))
        case let .voiceTurn(question, outline, context):
            return (question.count, 0, outline.utf8.count + Self.bytes(context))
        }
    }

    private static func bytes(_ strings: String...) -> Int {
        strings.reduce(0) { $0 + $1.utf8.count }
    }

    private static func bytes(_ strings: [String]) -> Int {
        strings.reduce(0) { $0 + $1.utf8.count }
    }

    private static func bytes(_ terms: [LookupTerm]) -> Int {
        terms.reduce(0) { $0 + $1.term.utf8.count + $1.explanation.utf8.count }
    }

    private static func bytes(_ units: [LookupUnit]) -> Int {
        units.isEmpty ? 0 : String(describing: units).utf8.count
    }

    private static func bytes(_ context: VoiceTurnContext) -> Int {
        context.blocks.utf8.count + context.conversation.reduce(0) { $0 + $1.text.utf8.count }
    }

    private static func bytes(_ material: AuthoringRunner.Request.Material) -> Int {
        switch material {
        case let .lookup(detail, facts, terms, units, _, promise, usualAnswer, followUps):
            bytes(detail, facts, promise, usualAnswer) + bytes(terms) + bytes(units) + bytes(followUps)
        case let .work(debrief, units, detail, facts, terms, _, promise, usualAnswer, followUps):
            bytes(detail, facts, promise, usualAnswer) + bytes(terms) + bytes(units) + bytes(followUps)
                + String(describing: debrief).utf8.count
        case let .voiceTurn(outline, context):
            outline.utf8.count + bytes(context)
        }
    }
}
