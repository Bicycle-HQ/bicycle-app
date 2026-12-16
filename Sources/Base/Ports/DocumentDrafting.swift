import Foundation

// Plan staging starts a new document's first draft through this; `DocumentDrafter` (Compose) implements it.

public struct DocumentDraft: Sendable, Equatable {
    /// In the kind's section order.
    public var blocks: [EditableBlock]
    /// At most one short spoken question.
    public var question: String?

    public init(blocks: [EditableBlock], question: String? = nil) {
        self.blocks = blocks
        self.question = question
    }
}

public protocol DocumentDrafting: Sendable {
    /// Nil when the model failed or had nothing to add.
    func draft(kind: DocumentKind, input: DocumentDraftInput) async -> DocumentDraft?
}

extension DocumentDraft {
    /// Each section's first drafted block takes the seeded empty body block's id. A heading with no body block is skipped.
    public func amendments(onto seeded: EditableDocument, surface: SurfaceID = "") -> [(Address, [EditableBlock])] {
        var bodies: [(heading: String, blocks: [EditableBlock])] = []
        let sectionHeadings = seeded.blocks.filter { $0.kind == .heading }
            .map { EditableDocument.headingText($0.markdown).lowercased() }
        for block in blocks {
            let heading = EditableDocument.headingText(block.markdown)
            if block.kind == .heading, sectionHeadings.contains(heading.lowercased()) {
                bodies.append((heading, []))
            } else {
                // A subheading belongs to its section; dropping it would drop the paragraphs below it.
                if bodies.isEmpty, let first = seeded.blocks.first(where: { $0.kind == .heading }) {
                    bodies.append((EditableDocument.headingText(first.markdown), []))
                }
                if !bodies.isEmpty { bodies[bodies.count - 1].blocks.append(block) }
            }
        }
        var out: [(Address, [EditableBlock])] = []
        for (heading, drafted) in bodies where !drafted.isEmpty {
            guard let index = seeded.blocks.firstIndex(where: {
                      $0.kind == .heading
                          && EditableDocument.headingText($0.markdown).caseInsensitiveCompare(heading) == .orderedSame
                  }),
                  index + 1 < seeded.blocks.count, seeded.blocks[index + 1].kind != .heading else { continue }
            let target = seeded.blocks[index + 1].id
            var placed = drafted
            placed[0].id = target
            out.append((Address(surface: surface, part: target), placed))
        }
        return out
    }
}
